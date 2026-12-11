"""Link checks LNK-1 to LNK-5 from deployment/01b-link-checks.md. Standard library only.

    python deployment/ci/link-check.py            # offline checks (LNK-1, 3, 4, 5)
    python deployment/ci/link-check.py --online   # also LNK-2: fetch every external URL in the docs

Run from the repository root, after `npm run build` (LNK-5 reads web/dist).
Prints one line per check, "RESULT <id> <pass|fail|warn> <reason>", with details above it.
Exits 1 when any check fails.
"""
from __future__ import annotations

import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Dict, List, Set, Tuple

ROOT = Path.cwd()
FAILED = False

# Addresses written as examples or placeholders, never meant to be opened.
EXAMPLE_HOSTS = {"evil.example", "example.com", "127.0.0.1", "localhost", "your-server"}
# URLs inside the built app that are never fetched: XML namespaces and error-text links.
INERT_URL = re.compile(r"^https?://(www\.w3\.org/|react\.dev/errors|reactjs\.org/docs/error-decoder|github\.com/remarkjs|github\.com/syntax-tree)")


def result(check: str, status: str, reason: str) -> None:
    global FAILED
    if status == "fail":
        FAILED = True
    print(f"RESULT {check} {status} {reason}")


def tracked(pattern: str) -> List[Path]:
    out = subprocess.run(["git", "ls-files", pattern], capture_output=True, text=True, check=True).stdout
    return [ROOT / line for line in out.splitlines() if line]


# ---------------------------------------------------------------- markdown
FENCE = re.compile(r"^\s*(```|~~~)")
MD_LINK = re.compile(r"(?<!!)\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)|!\[[^\]]*\]\(([^)\s]+)\)")
BARE_URL = re.compile(r"(?<![(<\"'`])\bhttps?://[^\s)>\]`\"']+")
INLINE_CODE = re.compile(r"`[^`]*`")


def slug(heading: str) -> str:
    """GitHub's anchor for a heading."""
    text = re.sub(r"[`*_]|\[([^\]]*)\]\([^)]*\)", r"\1", heading.strip().lower())
    text = re.sub(r"[^\w\- ]", "", text)
    return text.replace(" ", "-")


def md_parts(path: Path) -> Tuple[List[Tuple[int, str]], Set[str]]:
    """(line, link target) pairs outside code, and the file's heading anchors."""
    links: List[Tuple[int, str]] = []
    anchors: Set[str] = set()
    seen: Dict[str, int] = {}
    in_code = False
    for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if FENCE.match(line):
            in_code = not in_code
            continue
        if in_code:
            continue
        m = re.match(r"^#{1,6}\s+(.*)$", line)
        if m:
            base = slug(m.group(1))
            count = seen.get(base, 0)
            anchors.add(base if count == 0 else f"{base}-{count}")
            seen[base] = count + 1
        text = INLINE_CODE.sub("", line)
        for lm in MD_LINK.finditer(text):
            links.append((n, lm.group(1) or lm.group(2)))
        for um in BARE_URL.finditer(MD_LINK.sub("", text)):
            links.append((n, um.group(0).rstrip(".,;:")))
    return links, anchors


def check_docs(online: bool) -> None:
    docs = tracked("*.md")
    anchors = {p.resolve(): md_parts(p)[1] for p in docs}
    broken: List[str] = []
    external: Dict[str, List[str]] = {}
    for doc in docs:
        links, own = md_parts(doc)
        for n, target in links:
            where = f"{doc.relative_to(ROOT)}:{n}"
            if re.match(r"^[a-z]+:", target):
                if target.startswith(("http://", "https://")):
                    external.setdefault(target, []).append(where)
                continue
            file_part, _, anchor = target.partition("#")
            dest = (doc.parent / file_part).resolve() if file_part else doc.resolve()
            if file_part and not dest.exists():
                broken.append(f"{where}: {target} (no such file)")
            elif anchor and dest.suffix == ".md" and anchor not in anchors.get(dest, own if not file_part else set()):
                broken.append(f"{where}: {target} (no such heading)")
    for b in broken:
        print("  " + b)
    total = sum(len(md_parts(d)[0]) for d in docs)
    if broken:
        result("LNK-1", "fail", f"{len(broken)} broken relative link(s) in {len(docs)} documents")
    else:
        result("LNK-1", "pass", f"{total} links in {len(docs)} documents; every file and heading exists")

    if not online:
        result("LNK-2", "warn", f"{len(external)} external URLs not fetched (run with --online)")
        return
    bad: List[str] = []
    checked = 0
    for url, wheres in sorted(external.items()):
        host = re.sub(r"^https?://([^/:?#]+).*$", r"\1", url)
        if host in EXAMPLE_HOSTS or "<" in url:
            continue
        checked += 1
        status = fetch_status(url)
        if not (200 <= status < 400):
            bad.append(f"{url} -> {status or 'no answer'} (in {', '.join(wheres)})")
    for b in bad:
        print("  " + b)
    if bad:
        result("LNK-2", "fail", f"{len(bad)} of {checked} external URLs don't answer")
    else:
        result("LNK-2", "pass", f"all {checked} external URLs answer (example addresses skipped)")


def fetch_status(url: str) -> int:
    headers = {"User-Agent": "kb-link-check/1.0"}
    for method in ("HEAD", "GET"):
        try:
            req = urllib.request.Request(url, method=method, headers=headers)
            with urllib.request.urlopen(req, timeout=20) as r:  # nosec B310 - fixed http(s) URLs from our docs
                return r.status
        except urllib.error.HTTPError as e:
            if method == "HEAD" and e.code in (403, 405, 404, 429):
                continue   # some sites refuse HEAD; try GET
            return e.code
        except Exception:
            if method == "GET":
                return 0
    return 0


# ---------------------------------------------------------------- UI and API
def norm(path: str) -> str:
    path = re.sub(r"\$\{[^}]*\}", "{p}", path)
    path = re.sub(r"\{[^}/]+\}", "{p}", path)
    return path.rstrip("/") or "/"


def check_ui_api() -> None:
    app = (ROOT / "server/app.py").read_text(encoding="utf-8")
    server: Set[Tuple[str, str]] = set()
    for method, path in re.findall(r'@app\.(get|post|put|delete|patch)\("(/api/[^"]*)"', app):
        server.add((method.upper(), norm(path)))
    ui: Dict[Tuple[str, str], str] = {}
    for f in sorted((ROOT / "web/src").rglob("*.js*")):
        text = f.read_text(encoding="utf-8")
        for method, path in re.findall(r"req\(\s*'(\w+)'\s*,\s*[`'](/api/[^`']*)[`']", text):
            ui[(method.upper(), norm(path))] = str(f.relative_to(ROOT))
        for path, opts in re.findall(r"fetch\(\s*[`'](/api/[^`']*)[`']\s*,\s*(\{[^}]*\})", text):
            m = re.search(r"method:\s*'(\w+)'", opts)
            ui[((m.group(1) if m else "GET").upper(), norm(path))] = str(f.relative_to(ROOT))
    missing = sorted(k for k in ui if k not in server)
    unused = sorted(k for k in server if k not in ui and k[1] != "/api/health")
    for method, path in missing:
        print(f"  UI calls {method} {path} ({ui[(method, path)]}) but the server has no such route")
    for method, path in unused:
        print(f"  server route {method} {path} is not used by the UI")
    if missing:
        result("LNK-3", "fail", f"{len(missing)} UI call(s) with no server route")
    elif unused:
        result("LNK-3", "warn", f"all {len(ui)} UI calls have routes; {len(unused)} route(s) unused by the UI")
    else:
        result("LNK-3", "pass", f"all {len(ui)} UI calls match server routes")


def check_ui_links() -> None:
    src = ROOT / "web/src"
    app = (src / "App.jsx").read_text(encoding="utf-8")
    routes = [p for p in re.findall(r'<Route\s+path="([^"]+)"', app) if p != "*"]
    patterns = [re.compile("^" + re.sub(r":[^/]+", "[^/]+", r) + "$") for r in routes]
    ids: Set[str] = set()
    links: List[Tuple[str, str]] = []
    dynamic = 0
    for f in sorted(src.rglob("*.jsx")):
        text = f.read_text(encoding="utf-8")
        ids.update(re.findall(r'\bid=["\']([\w-]+)["\']', text))
        ids.update(re.findall(r'\bid:\s*["\']([\w-]+)["\']', text))
        ids.update(re.findall(r'id=\{`([\w-]+)`\}', text))
        for m in re.finditer(r'\bto=(?:"([^"]+)"|\{`([^`]+)`\}|\{([^}]+)\})', text):
            if m.group(3):
                dynamic += 1
                continue
            target = m.group(1) or re.sub(r"\$\{[^}]*\}", "x", m.group(2))
            links.append((f"{f.relative_to(ROOT)}", target))
    bad: List[str] = []
    for where, target in links:
        path, _, anchor = target.partition("#")
        if not any(p.match(path or "/") for p in patterns):
            bad.append(f"{where}: {target} (no route)")
        elif anchor and anchor not in ids:
            bad.append(f"{where}: {target} (no element with id '{anchor}')")
    for b in bad:
        print("  " + b)
    if bad:
        result("LNK-4", "fail", f"{len(bad)} in-app link(s) lead nowhere")
    else:
        result("LNK-4", "pass", f"{len(links)} in-app links match {len(routes)} routes ({dynamic} built at run time, checked by LNK-6)")


def check_bundle() -> None:
    dist = ROOT / "web/dist"
    index = dist / "index.html"
    if not index.exists():
        result("LNK-5", "fail", "web/dist/index.html is missing: build the web app first")
        return
    html = index.read_text(encoding="utf-8")
    refs = re.findall(r'(?:src|href)="([^"]+)"', html)
    missing = [r for r in refs if not r.startswith(("http://", "https://", "data:", "#")) and not (dist / r.lstrip("/")).exists()]
    external_refs = [r for r in refs if r.startswith(("http://", "https://", "//"))]
    loads: List[str] = []
    inert = 0
    for f in dist.rglob("*"):
        if f.suffix not in (".js", ".css", ".html"):
            continue
        text = f.read_text(encoding="utf-8", errors="replace")
        for u in re.findall(r"url\(\s*['\"]?(https?://[^'\")]+)", text):
            loads.append(f"{f.relative_to(dist)}: css url({u})")
        for u in re.findall(r"(?:fetch|import)\(\s*['\"`](https?://[^'\"`]+)", text):
            loads.append(f"{f.relative_to(dist)}: {u}")
        inert += sum(1 for u in re.findall(r"https?://[^\s'\"`)]+", text) if INERT_URL.match(u))
    for m in missing:
        print(f"  index.html refers to {m}, which isn't in web/dist")
    for e in external_refs + loads:
        print(f"  loads from outside the app: {e}")
    if missing or external_refs or loads:
        result("LNK-5", "fail", f"{len(missing)} missing file(s), {len(external_refs) + len(loads)} outside load(s)")
    else:
        result("LNK-5", "pass", f"all {len(refs)} files index.html refers to exist; nothing loads from outside the app ({inert} inert URLs in text)")


if __name__ == "__main__":
    check_docs(online="--online" in sys.argv)
    check_ui_api()
    check_ui_links()
    check_bundle()
    sys.exit(1 if FAILED else 0)
