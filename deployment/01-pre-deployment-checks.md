# 1 of 3: Pre-deployment checks

Run these before anything is deployed, then the security audit in [01a-security-audit.md](01a-security-audit.md) and the link checks in [01b-link-checks.md](01b-link-checks.md). Then run [02-during-deployment-checks.md](02-during-deployment-checks.md) while deploying, and [03-post-deployment-checks.md](03-post-deployment-checks.md) once the new version is live.

The checks come from the security audits of 2026-12-08 and 2026-12-09. They cover the CLI (`main.py`, `core/`, `rag/`), the web server (`server/`) and the web UI (`web/`).

## Rules for all three files

- Run every check in order. Each check gives a command or a place to look, and a pass condition.
- **Blocker:** a failure stops the deployment. Report it, and continue only if the person deploying accepts that specific risk by naming its check ID.
- **Blocker if exposed:** a Blocker when the app can be reached from anywhere other than the machine it runs on. Otherwise it's a Warning.
- **Blocker if shared:** a Blocker when more than one person will use the same deployment. Otherwise it's a Warning.
- **Warning:** never stops the deployment, but goes in the report.
- Run commands from the repository root in bash, unless a check says otherwise.
- "At audit" notes describe the code on 2026-12-09. Re-run each check; don't rely on the note.
- At the end of each file, report a table with one row per check: ID, result (pass, fail, accepted risk or skipped), and a one-line reason.

## Repository and data exposure

**PRE-1: No secrets in the repository (Blocker)**
```bash
git ls-files | grep -E '(^|/)\.env$'          # must print nothing
git grep -nIE 'AIza[0-9A-Za-z_-]{30,}|sk-[A-Za-z0-9]{20,}|ghp_[A-Za-z0-9]{30,}|-----BEGIN [A-Z ]*PRIVATE KEY' $(git rev-list --all)   # must print nothing
```
These patterns catch common key formats only. If a scanner such as `gitleaks` is available, run it too: `gitleaks detect --source ..`.
At audit: pass.

**PRE-2: The repository's visibility matches its contents (Blocker)**
```bash
curl -s https://api.github.com/repos/manideep-vibecodes/KB | python -c "import sys,json; print(json.load(sys.stdin).get('visibility'))"
```
Pass: a person confirms that everything in the repo may be public, or the repo is private. A private repo returns 404 here without a token.
At audit: the repo is **public**, including the architecture documents in `Arch_Docs/`, which describe the planned Azure and AWS designs and their weaknesses.

**PRE-3: The third-party code may be redistributed (Warning; Blocker if the repo is public)**
Pass: this project, copied from `parthsharma1011/ProductionRAG_hybrid_retrieval_bm25_CLI`, has a license that allows the use, or written permission from its author.
At audit: the original repo has no license, which by default means all rights are reserved.

**PRE-4: No compiled Python files are shipped (Warning)**
```bash
find . -name '__pycache__' -o -name '*.pyc'     # must print nothing in the deployment artifact
```
Compiled `.pyc` files can contain code that differs from the `.py` source next to them, and reviewers don't read them.
At audit: the original repo committed 11 `cpython-311` files. They weren't pushed to `KB`, but they're in the local folder.

## Secrets and data handling

**PRE-5: The Gemini key comes from the target's secret store (Blocker)**
Pass: in the target environment, `GEMINI_API_KEY` is set by its secret manager or environment settings, such as Azure Key Vault or AWS Secrets Manager. It isn't in a `.env` file copied into the image or server. The key is dedicated to this deployment rather than a developer's personal key, and it has a budget alert or spending cap.

**PRE-6: The documents may be sent to Google (Blocker)**
Every question, the retrieved passages and the recent conversation are sent to the Gemini API. Uploading also sends every passage for embedding.
Pass: the person deploying confirms that the data classification of the documents allows this. The key must also be on a paid Gemini API tier or Vertex AI, whose terms don't let Google use the content to improve its products; the free tier's terms do.

## Supply chain

**PRE-7: Python dependencies are pinned with hashes (Blocker)**
Pass: a lock file such as `requirements.lock`, made with `pip-compile --generate-hashes requirements.txt requirements-server.txt`, exists and is what the deployment installs.
At audit: fail. Both requirements files use `>=` with no hashes, so each install can pull different versions.

**PRE-8: Minimum safe versions (Blocker)**
Pass: the lock file has at least these versions: `pypdf>=6.21.4`, `python-multipart>=0.0.31`, `fastapi>=0.109.1`.
At audit: fail. The floor is `pypdf>=3.0.0`, which allows versions affected by about 70 published denial-of-service advisories (crafted PDFs causing infinite loops or memory exhaustion). There's no floor for `python-multipart`, which has had denial-of-service fixes up to 0.0.31 and an arbitrary-file-write fix in 0.0.22.

**PRE-9: No known vulnerabilities in the Python packages (Blocker for High or Critical)**
```bash
pip-audit -r requirements.lock --require-hashes
```
Pass: no High or Critical findings, and every other finding is listed in the report. One known finding has no fix yet: diskcache `GHSA-w8v5-vhqr-4h9v`, which is handled by PRE-21.

**PRE-10: No brand-new releases (Warning)**
Pass: every pinned package version was released at least 7 days before the deployment. Freshly published versions are how most package hijacks reach users, before anyone notices.
At audit: `fastapi`, `pypdf`, `google-genai`, `uvicorn` and `faiss-cpu` all had releases from the previous 5 days, and an unpinned install would have pulled them.

**PRE-11: Package names and sources are right (Warning)**
Pass: the installed names match exactly: `faiss-cpu`, `rank-bm25`, `pypdf`, `python-dotenv`, `google-genai`, `diskcache`, `numpy`, `rich`, `tqdm`, `fastapi`, `uvicorn`, `python-multipart`, and for tracing `opentelemetry-sdk`, `opentelemetry-exporter-otlp-proto-http` and `opentelemetry-instrumentation-fastapi` (with their `opentelemetry-*` dependencies). Lookalike names, such as `fpdf` instead of `fpdf2` in `demo_pdf.py`, aren't installed.
Note that `faiss-cpu` is a community-built package, not one published by Meta. It and `google-genai` list no source repository on PyPI.

**PRE-12: Unused heavy dependencies removed (Warning)**
Pass: `sentence-transformers` isn't in the requirements. Nothing imports it, and it pulls in PyTorch and model downloads from Hugging Face.
At audit: fail.

**PRE-13: The web app builds from its lockfile only (Blocker)**
```bash
cd web && npm ci && npm audit --omit=dev && npm run build
```
Pass: `npm ci` succeeds without changing `package-lock.json`, `npm audit` reports no High or Critical issues, and the build succeeds.
At audit: pass, with 0 known vulnerabilities.

**PRE-14: The npm lockfile has no unexpected sources, install scripts or known-bad versions (Blocker)**
```bash
cd web && python - <<'EOF'
import json
pk = json.load(open('package-lock.json'))['packages']
print('non-npmjs:', [k for k, v in pk.items() if k and not v.get('resolved', '').startswith('https://registry.npmjs.org/')])
print('no integrity:', [k for k, v in pk.items() if k and not v.get('integrity')])
print('install scripts:', [k for k, v in pk.items() if v.get('hasInstallScript')])
EOF
```
Pass: the first two lists are empty, and the only install scripts are `node_modules/fsevents`, which is macOS-only, and `node_modules/core-js` (needed by `posthog-js` since v0.08), whose postinstall only prints a funding message. Installs always use `--ignore-scripts`, so neither runs. Also confirm that no locked version is on a published list of compromised npm releases, such as the September 2025 `chalk`/`debug` hijack and the "Shai-Hulud" worm.
At audit: pass. 156 packages, all from npmjs with checksums, and none of the September 2025 compromised versions.

**PRE-15: Changes from the original author were reviewed (Blocker)**
Pass: a person has read and approved anything pulled from the original repo since the last deployment. The original repo's history is kept at `C:\Users\MNulu\ProductionRAG_upstream.git`.

## Code fixes

**PRE-16: Cross-site requests are rejected (Blocker)**
Pass: `server/app.py` rejects state-changing requests whose `Origin` header isn't the app's own address, or that lack a required custom header such as `X-Requested-With`. If logins use cookies, those cookies are `SameSite=Lax` or `Strict`.
At audit: fail, confirmed by test on 2026-12-09. Multipart uploads to `POST /api/documents` and empty `POST` requests (`/api/reindex`, `/api/documents/{name}/reindex`, `/api/cache/clear`, `/api/conversation/reset`) are accepted from any origin. Routes with a JSON body (`/api/ask`, `PUT /api/settings`) return 422 for the content types a cross-site form can send, so they're protected.

**PRE-17: The Host header is checked (Blocker)**
```bash
grep -n "TrustedHostMiddleware" server/app.py
```
Pass: `TrustedHostMiddleware` lists only the hosts the app is served on.
At audit: fail, confirmed by test. A spoofed Host is accepted, which allows DNS rebinding: a website re-pointing its own domain at the app so it can read the API.

**PRE-18: Login and admin rights (Blocker if exposed)**
Pass: every route requires login. Uploading, removing, re-indexing and changing settings are limited to admins. The settings include the system prompt, so anyone who can change them can quietly change every answer.
At audit: no login exists.

**PRE-19: Users can't see each other's data (Blocker if shared)**
Pass: conversation memory, the answer history (`/api/conversation`) and the answer cache are kept per user.
At audit: fail. All three are global, so every user sees and continues everyone else's conversation, and earlier questions are sent to the model with someone else's question.

**PRE-20: Indexes are not loaded with pickle (Blocker)**
```bash
grep -rn "pickle.load" core server     # must print nothing
```
Pass: index metadata is saved and loaded as JSON, and the BM25 index is rebuilt from that text when loading.
At audit: fail. `core/bm25_store.py` and `core/vector_store.py` load `.pkl` files, so a tampered `.index/` folder runs code at startup. This mostly matters when an index is copied in or kept on shared storage; someone who can already write the code folder doesn't need it.

**PRE-21: The answer cache doesn't use pickle (Blocker if `.cache/` is on shared or persistent storage; otherwise Warning)**
Pass: the cache stores JSON (for example diskcache's `JSONDisk`, with answers stored as JSON strings), or `.cache/` is private to the app's user and on local storage only.
At audit: fail. diskcache pickles values by default, which is advisory `GHSA-w8v5-vhqr-4h9v` with no fixed version, and `server/kb.py` stores dictionaries in it.

**PRE-22: Images aren't shown in answers (Blocker)**
```bash
grep -n "disallowedElements\|allowedElements" web/src/pages/Ask.jsx
```
Pass: `ReactMarkdown` in `Ask.jsx` doesn't render `img`, for example with `disallowedElements={['img']}`. A Content-Security-Policy `img-src 'self' data:` is a good second layer (POST-10).
At audit: fail. A document carrying hidden instructions can make an answer include an image whose address carries the conversation, which the browser then sends to an outside server.

**PRE-23: Request sizes are limited (Blocker if exposed)**
Pass: the proxy or the app limits the body size of every request. The upload route limits the number of files and their total size before reading them.
At audit: fail. There's no body limit anywhere, and each upload is read fully into memory before the 25 MB check.

**PRE-24: PDF parsing can't hang the server (Warning; Blocker if people outside the team can upload)**
Pass: PDFs are parsed in a separate process with a time and memory limit, including the check in `save_uploads`, and `pypdf` meets PRE-8.
At audit: fail. Parsing runs in the request and job threads with no limits.

**PRE-25: Rate limits and cost caps (Blocker if exposed)**
Pass: per-user rate limits apply to `/api/ask`, uploads, re-index and `/api/settings/estimate`. The last one re-splits every document on each call. There's also a daily cap on Gemini spend.
At audit: fail. No limits exist.

**PRE-26: API docs are turned off (Warning)**
```bash
grep -n "docs_url\|openapi_url" server/app.py
```
Pass: both are `None` in production.
At audit: fail. The docs are served at `/api/docs` and `/api/openapi.json`.

**PRE-27: Error messages don't expose details (Warning)**
Pass: `friendly_error` in `server/kb.py` no longer returns raw error text (`msg[:200]`) to the browser, and logs it on the server instead.

**PRE-28: One process owns the index (Blocker)**
Pass: the deployment runs exactly one server process and one replica (`--workers 1`). Otherwise the state is moved out of memory first.
Why: indexing jobs, the conversation and the lock all live in one process's memory. Two processes would rebuild and overwrite `.index/` independently and give users different answers.

**PRE-29: Audit logging (Warning)**
Pass: uploads, removals, re-index jobs and settings changes are logged with the user, time and file name. The logs never contain the API key or document text.
At audit: fail. There are no logs beyond uvicorn's access log.

**PRE-30: Correctness issues that affect trust in answers (Warning)**
- Re-indexing with a new embedding model changes a shared setting (`cfg.embedding_model`) while questions may be running. A question asked during the swap can be embedded with the wrong model and get poor results without any error.
- A passage ID is the start of an MD5 hash of its text. Identical passages in two documents share an ID and merge during ranking, so a citation can name the wrong document. Security scanners also flag MD5 (Bandit B324), although it isn't used for security here.
- Indexing jobs add warnings without holding the lock.

## Release and target checks

Added in v0.05. `checks.sh` runs PRE-31, PRE-32 (lock part) and PRE-35. The VM audit (`run-on-vm.sh audit <env> <version> pre`) runs PRE-32 (Python part), PRE-33, PRE-37 and PRE-38, and the post-install audit runs PRE-36.

**PRE-31: The version is recorded (Blocker)**
Pass: the version being deployed has a row in the README's Versions table. The Deploy workflow also writes it into the release's `VERSION` file, and the VM audit compares that file with the version asked for.

**PRE-32: The lock file matches its inputs and the target (Blocker)**
Pass: every package in `requirements-deploy.in` is pinned in `requirements.lock`, and the lock's header says Python 3.12, the VM's Python version. A lock that's out of date means the deployment installs something nobody checked.

**PRE-33: The VM has room (Blocker)**
Pass: at least 2 GB of disk and 1 GB of memory are free, and the service's port is free or already used by that same service.

**PRE-34: Rollback still works with the data (Warning)**
Pass: the rollback target can read the data the new version leaves behind, or the report says what a rollback costs. At v0.05: backups older than v0.04 expect the old pickle index. Rolling back to one leaves the knowledge base empty until the documents are re-indexed, because the files themselves are kept.

**PRE-35: Saved state fits the new code (Blocker)**
Pass: the default answer model, the fallback model and the default embedding model are all among the choices the app offers, and every default setting is within its allowed range. Saved settings that no longer fit are reset by `server/settings.py` when it loads.

**PRE-36: The models work with the target's key (Blocker)**
Pass: after installing, the app's own model check shows the default model and the fallback model as available to the key. Any other offered model that's unavailable is listed as a Warning. This catches the "model no longer available to new users" failure that removed Gemini 2.5 Flash.

**PRE-37: Production follows staging (Blocker, production only)**
Pass: staging runs the same version, with no `Traceback` or `ERROR` lines in its log since it started.

**PRE-38: The shared VM stays shared (Blocker)**
Pass: the service name and port don't collide with the other team's `kb` (port 8000), and nothing of theirs is changed: their service, their nginx (SEC-7) and their `kbdeploy` user and sudo rule.

**PRE-39: Session recordings may be sent to PostHog (Blocker where `POSTHOG_PROJECT_TOKEN` is set)**
With the token set for a copy, the browser records sessions with PostHog (`web/src/analytics.js`) through `/ingest` on the same site, which nginx forwards to PostHog (US Cloud, project 808624). Recordings mask all text and inputs; autocapture, feature flags, referrer and campaign data are off; document names are removed from addresses and titles; each recording carries the logged-in username.
Pass: the person deploying confirms that users may be recorded this way, and nginx's `/ingest/` location strips the `Authorization` and `Cookie` headers before forwarding. Copies without the token never load PostHog.

## What these checks don't cover

Tell the person deploying about these gaps in the final report.

- There's no full scan of indirect Python dependencies until PRE-9 runs against a real lock file. The 2026-12-09 audit only checked the latest version of each direct dependency.
- Bandit and gitleaks run in CI since v0.05 (SEC-1, SEC-2). Semgrep and a dynamic scanner such as OWASP ZAP aren't run.
- `npm audit` and `pip-audit` only know about published advisories. They can't detect a malicious package nobody has reported yet.
- The cross-site and Host findings were confirmed against a FastAPI app with the same routes, not the full server.
- Recent Chrome versions ask permission before a public website can reach `localhost` (Local Network Access). That reduces the cross-site risk on a developer's machine, but not in other browsers or once the app is deployed with logins.
- The cloud setup itself (network rules, identity, storage, backups) isn't covered. Use the review documents in `Arch_Docs/` for that.
