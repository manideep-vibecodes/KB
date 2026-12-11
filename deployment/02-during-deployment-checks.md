# 2 of 3: During-deployment checks

Run these while the deployment is in progress, after every check in [01-pre-deployment-checks.md](01-pre-deployment-checks.md), [01a-security-audit.md](01a-security-audit.md) and [01b-link-checks.md](01b-link-checks.md) has passed or had its risk accepted. Then run [03-post-deployment-checks.md](03-post-deployment-checks.md).

The rules (Blocker, Blocker if exposed, Warning, and the results table) are in the pre-deployment file. A failed Blocker here means stop, and roll back if the new version is already running.

**DUR-1: Deploy a known commit (Blocker)**
```bash
git fetch origin && git rev-parse HEAD origin/Staging      # the two SHAs must match
```
Pass: the deployment builds from one specific commit of the `Staging` branch, its full SHA is recorded in the report, and the pre-deployment checks ran against that same commit.

**DUR-2: Install exactly what was checked (Blocker)**
Pass: Python packages are installed with `pip install --require-hashes -r requirements.lock` into a fresh virtual environment. The web app is built with `npm ci && npm run build` in a clean checkout.
Never use `run.sh` for deployments. It installs unpinned packages whenever they're missing and runs `npm install`, which can change the lockfile.

**DUR-3: No local state or test data is copied (Blocker)**
Pass: none of these reach the target: `.env`, `.index/`, `.index.tmp/`, `.cache/`, `.kb/`, `web/node_modules/`, `__pycache__/`, `*.pyc`, or the original project's `.git` history.
Also decide on purpose whether `files/AI_QnA_Guide_Extended.pdf`, the sample document from the original repo, belongs in this deployment (Warning).

**DUR-4: The server isn't directly reachable (Blocker)**
Pass: uvicorn listens on `127.0.0.1` or a private network only. Outside traffic arrives through a proxy or gateway that provides HTTPS, login (PRE-18), a body size limit (PRE-23) and rate limits (PRE-25).
If the proxy passes client addresses, start uvicorn with `--proxy-headers --forwarded-allow-ips=<proxy address>`, never `*`. Never start uvicorn on `0.0.0.0` with a public address.

**DUR-5: The secret is injected, not written to disk (Blocker)**
Pass: `GEMINI_API_KEY` reaches the process as an environment variable from the secret store. It doesn't appear in the image, in a file on the server, in deployment logs or in shell history.
```bash
grep -rn "AIza" <deployment-log-dir> 2>/dev/null     # must print nothing
```

**DUR-6: Exactly one server process (Blocker)**
Pass: started with `--workers 1` and without `--reload`, with one replica behind the proxy (PRE-28). Autoscaling is turned off for this service.

**DUR-7: Least privilege on the host (Blocker if exposed)**
Pass: the server runs as a dedicated non-root user. It can write only to `files/`, `.index/`, `.cache/` and `.kb/`; the code, `web/dist/` and the virtual environment are read-only to it. `.index/` and `.cache/` aren't on storage that other services or users can write to (PRE-20, PRE-21).

**DUR-8: The index is built fresh on the target (Blocker)**
Pass: the index is built on the target from the approved documents, through the Documents page or `POST /api/reindex`, rather than copied in. Watch the job with `GET /api/status` until `job.state` is `done`. The `documents` and `passages` counts must match what's expected, and every entry in `job.warnings` goes in the report.

**DUR-9: The new version starts cleanly (Blocker)**
```bash
curl -fsS "${AUTH[@]}" "$BASE/api/status"
```
Pass: returns JSON with the expected counts and no `job.error`. `AUTH` holds the login headers or cookie for the target, such as `AUTH=(-H "Authorization: Bearer <token>")`.
Rollback trigger: if the check fails, or the error rate or response times rise noticeably within 15 minutes, switch back to the previous version (POST-14).
