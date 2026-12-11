"""HTTP API and web UI for the knowledge base.

Run with ./run.sh, or:  .venv/bin/python -m uvicorn server.app:app --host 127.0.0.1 --port 8000
"""
from __future__ import annotations

import os

os.environ.setdefault("OMP_NUM_THREADS", "1")  # same as main.py: FAISS and OpenMP on macOS
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")

import asyncio
import json
import sys
import threading
from contextlib import asynccontextmanager
from pathlib import Path
from typing import List, Optional
from urllib.parse import urlsplit

from dotenv import load_dotenv

REPO = Path(__file__).resolve().parent.parent
load_dotenv(REPO / ".env")
if str(REPO) not in sys.path:
    sys.path.insert(0, str(REPO))

if not os.environ.get("GEMINI_API_KEY"):
    raise SystemExit("GEMINI_API_KEY is not set. Add it to the .env file next to main.py.")

from fastapi import FastAPI, File, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from server.auth import FAILURE_DELAY_S, REALM, authenticator
from server.kb import LOCAL_USER, Busy, KnowledgeBase, NotFound
from server.settings import SettingsError
from server import telemetry

WEB_DIST = REPO / "web" / "dist"

kb: Optional[KnowledgeBase] = None


@asynccontextmanager
async def lifespan(_app: FastAPI):
    global kb
    kb = KnowledgeBase()
    if kb.needs_rebuild:
        # The index on disk is from before v0.04 (pickle files, never loaded): rebuild it.
        kb.start_job("reindex")
    threading.Thread(target=kb.check_models, daemon=True).start()
    yield
    telemetry.shutdown()


app = FastAPI(title="Knowledge base", lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)
telemetry.setup(app)   # off unless OTEL_EXPORTER_OTLP_ENDPOINT is set

# ---------------------------------------------------------------- request guards
# KB_ALLOWED_HOSTS: comma-separated host names this server answers to (no ports).
ALLOWED_HOSTS = [h.strip().lower() for h in os.environ.get("KB_ALLOWED_HOSTS", "127.0.0.1,localhost").split(",") if h.strip()]
UNSAFE_METHODS = {"POST", "PUT", "PATCH", "DELETE"}
SECURITY_HEADERS = {
    "Content-Security-Policy": (
        "default-src 'self'; img-src 'self' data:; font-src 'self' data:; style-src 'self' 'unsafe-inline'; "
        "connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'"
    ),
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
    "X-Frame-Options": "DENY",
}


def _host_only(value: str) -> str:
    """'Localhost:8001' -> 'localhost'; '[::1]:80' -> '::1'."""
    value = value.strip().lower()
    if value.startswith("["):
        return value[1:].split("]", 1)[0]
    return value.rsplit(":", 1)[0] if value.count(":") == 1 else value


def _request_allowed(method: str, headers) -> Optional[str]:
    """Return a reason to refuse the request, or None to let it through."""
    # Host check (PRE-17): stops DNS rebinding.
    if _host_only(headers.get("host", "")) not in ALLOWED_HOSTS:
        return "Unknown host."
    if method in UNSAFE_METHODS:
        # Cross-site request check (PRE-16). Browsers always send Origin on these
        # methods; tools such as curl send neither header and are let through.
        if headers.get("sec-fetch-site", "") in ("cross-site", "same-site"):
            return "Cross-site requests are not allowed."
        origin = headers.get("origin")
        if origin is not None:
            parts = urlsplit(origin)
            if origin == "null" or parts.scheme not in ("http", "https") or (parts.hostname or "") not in ALLOWED_HOSTS:
                return "Cross-site requests are not allowed."
    return None


# Answers whether the app is up without a login, for deployment checks. It reveals nothing else.
PUBLIC_PATHS = {"/api/health"}


async def _login(request) -> Optional[JSONResponse]:
    """Set request.state.user, or return the response that refuses the request (PRE-18)."""
    if not authenticator.enabled:
        request.state.user = LOCAL_USER
        return None
    if request.url.path in PUBLIC_PATHS:
        request.state.user = None
        return None
    if not authenticator.configured():
        return JSONResponse({"detail": {"message": "Login is turned on, but no users are set up yet."}}, status_code=503)
    user, wrong = await asyncio.to_thread(authenticator.check, request.headers.get("authorization"))
    if user is None:
        if wrong:
            await asyncio.sleep(FAILURE_DELAY_S)
        return JSONResponse(
            {"detail": {"message": "Log in to use the knowledge base."}}, status_code=401,
            headers={"WWW-Authenticate": f'Basic realm="{REALM}", charset="UTF-8"'},
        )
    request.state.user = user
    return None


@app.middleware("http")
async def guard(request, call_next):
    reason = _request_allowed(request.method, request.headers)
    if reason:
        response = JSONResponse({"detail": {"message": reason}}, status_code=403)
    else:
        response = await _login(request)
        if response is None:
            telemetry.set_user(request.state.user)
            response = await call_next(request)
    for name, value in SECURITY_HEADERS.items():
        response.headers.setdefault(name, value)
    return response


def _kb() -> KnowledgeBase:
    if kb is None:   # only before startup finishes
        raise HTTPException(status_code=503, detail={"message": "The knowledge base is still starting."})
    return kb


def _error(status: int, message: str, **extra) -> HTTPException:
    return HTTPException(status_code=status, detail={"message": message, **extra})


class AskBody(BaseModel):
    question: str
    rerank: Optional[bool] = None


class EstimateBody(BaseModel):
    chunk_size: int
    chunk_overlap: int


@app.get("/api/health")
def health():
    k = _kb()
    with k.lock:
        job = dict(k.job or {})
        ready = k.vs.total_chunks > 0
    return {"ok": True, "index_ready": ready, "job_running": job.get("state") == "running", "job_error": bool(job.get("error"))}


# Session replay with PostHog (web/src/analytics.js). Off unless POSTHOG_PROJECT_TOKEN is set
# for this copy, so one build can record on production only. The browser sends to /ingest on
# this same site, which nginx forwards to PostHog; the Content-Security-Policy stays 'self'.
POSTHOG_TOKEN = os.environ.get("POSTHOG_PROJECT_TOKEN", "").strip()


@app.get("/api/analytics")
def analytics(request: Request):
    if not POSTHOG_TOKEN:
        return {"posthog": None}
    return {
        "posthog": {"token": POSTHOG_TOKEN, "api_host": "/ingest",
                    "ui_host": os.environ.get("POSTHOG_UI_HOST", "https://us.posthog.com")},
        "user": request.state.user,
    }


@app.get("/api/status")
def status(request: Request):
    return _kb().status(request.state.user)


@app.get("/api/conversation")
def conversation(request: Request):
    return _kb().conversation(request.state.user)


@app.post("/api/conversation/reset")
def reset_conversation(request: Request):
    return _kb().reset_conversation(request.state.user)


@app.post("/api/ask")
def ask(body: AskBody, request: Request):
    if len(body.question) > 4000:
        raise _error(422, "Keep questions under 4,000 characters.")
    user = request.state.user

    def lines():
        for event in _kb().ask(body.question, body.rerank, user):
            yield json.dumps(event) + "\n"

    return StreamingResponse(lines(), media_type="application/x-ndjson", headers={"Cache-Control": "no-store"})


@app.get("/api/suggestions")
def suggestions():
    return _kb().suggestions()


@app.get("/api/documents")
def documents():
    return _kb().documents()


@app.post("/api/documents")
async def upload(files: List[UploadFile] = File(...)):
    items = []
    for f in files:
        items.append((f.filename or "", await f.read()))
    try:
        saved, rejected = _kb().save_uploads(items)
        if not saved:
            raise _error(422, "None of these files can be indexed.", rejected=rejected)
        job = _kb().start_job("add", paths=saved)
    except Busy as exc:
        raise _error(409, str(exc))
    return {"job": job, "rejected": rejected}


@app.get("/api/documents/{name}")
def document(name: str):
    try:
        return _kb().document(name)
    except NotFound:
        raise _error(404, "This document isn't in the knowledge base.")


@app.post("/api/documents/{name}/reindex")
def reindex_document(name: str):
    try:
        return {"job": _kb().start_job("reindex-doc", doc=name)}
    except NotFound:
        raise _error(404, "This document isn't in the knowledge base.")
    except Busy as exc:
        raise _error(409, str(exc))


@app.delete("/api/documents/{name}")
def remove_document(name: str):
    try:
        return {"job": _kb().start_job("remove", doc=name)}
    except NotFound:
        raise _error(404, "This document isn't in the knowledge base.")
    except Busy as exc:
        raise _error(409, str(exc))


@app.post("/api/reindex")
def reindex_all():
    try:
        return {"job": _kb().start_job("reindex")}
    except Busy as exc:
        raise _error(409, str(exc))


@app.get("/api/jobs/current")
def current_job():
    return {"job": _kb().status()["job"]}


@app.get("/api/settings")
def get_settings():
    return _kb().settings_view()


@app.put("/api/settings")
def put_settings(values: dict):
    try:
        return _kb().update_settings(values)
    except SettingsError as exc:
        raise _error(422, "Fix the highlighted settings.", fields=exc.errors)
    except Busy as exc:
        raise _error(409, str(exc))


@app.post("/api/settings/estimate")
def estimate(body: EstimateBody):
    if not (128 <= body.chunk_size <= 1536 and 0 <= body.chunk_overlap < body.chunk_size):
        raise _error(422, "Overlap must be smaller than the passage size.")
    return {"passages": _kb().estimate(body.chunk_size, body.chunk_overlap)}


@app.post("/api/cache/clear")
def clear_cache():
    return _kb().clear_cache()


@app.api_route("/api/{rest:path}", methods=["GET", "POST", "PUT", "DELETE"])
def api_not_found(rest: str):
    return JSONResponse({"detail": {"message": "Not found."}}, status_code=404)


# ---------------------------------------------------------------- web UI

if (WEB_DIST / "assets").exists():
    app.mount("/assets", StaticFiles(directory=WEB_DIST / "assets"), name="assets")


@app.get("/{path:path}", include_in_schema=False)
def spa(path: str):
    index = WEB_DIST / "index.html"
    if not index.exists():
        return JSONResponse(
            {"detail": {"message": "The web UI is not built. Run ./run.sh, or: cd web && npm install && npm run build"}},
            status_code=503,
        )
    candidate = (WEB_DIST / path).resolve()
    if path and candidate.is_file() and WEB_DIST.resolve() in candidate.parents:
        return FileResponse(candidate)
    return FileResponse(index, headers={"Cache-Control": "no-cache"})
