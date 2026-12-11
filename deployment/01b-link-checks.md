# 1b of 3: Pre-deployment link checks

Run these after [01a-security-audit.md](01a-security-audit.md) and before [02-during-deployment-checks.md](02-during-deployment-checks.md). The rules are in [01-pre-deployment-checks.md](01-pre-deployment-checks.md).

"Links" here means every place one part of the project points at another, plus every page and API call a logged-in user reaches. A broken one shows up as a dead page, a failed button or a 404 that only users would notice.

## Where each check runs

| Check | Where | How |
|---|---|---|
| LNK-1 to LNK-5 | CI and the Deploy workflow | `python deployment/ci/link-check.py` (standard library only), called by `checks.sh` |
| LNK-2 | CI's weekly and manual runs, and every Deploy | the same script with `--online` |
| LNK-6 | The VM, after installing, and on demand (Actions → Rollback → audit) | `remote-audit.sh` |
| LNK-7 | The Deploy workflow | `deploy.yml` and the README badges |

Run it by hand from the repository root, after `cd web && npm run build`:

```bash
python deployment/ci/link-check.py --online
```

## Checks

**LNK-1: Links between documents (Blocker)**
Pass: every relative link in every tracked `.md` file points at a file that exists, and every `#section` link points at a heading that exists. Section names use GitHub's own anchor rules. Links inside code blocks are examples, so they're skipped.

**LNK-2: External links in documents (Warning)**
Pass: every external URL in the documents answers with a status below 400.
- Addresses that are examples by design are skipped: `evil.example`, `example.com`, `127.0.0.1`, `localhost`, `your-server` and anything containing `<…>`.
- It's a Warning because outside sites sometimes go down briefly. A failure on two weekly runs in a row means the link needs fixing.

**LNK-3: The UI calls only API routes that exist (Blocker)**
Pass: every `req('METHOD', '/api/…')` and `fetch('/api/…')` in `web/src` matches a route with the same method in `server/app.py`.

Server routes the UI doesn't use are listed as a Warning, except `/api/health`, which is for deployments. At audit (v0.05), `GET /api/jobs/current` is unused.

**LNK-4: In-app links lead to a page (Blocker)**
Pass: every `to="…"` in `web/src` matches a `<Route path>` in `App.jsx`, and every `#anchor` matches an `id` in the UI, for example `/settings#s-ret`. Links built at run time, such as a citation's document link, are covered by LNK-6.

**LNK-5: The built app is complete and self-contained (Blocker)**
Pass:
- Every file `web/dist/index.html` refers to exists in `web/dist`.
- Nothing in the bundle loads from another site: no external `src`/`href` in the HTML, no `url(http…)` in CSS, no `fetch`/`import` of an outside URL.

This matches the Content-Security-Policy (`default-src 'self'`): anything external would be blocked in the browser anyway, so it would be a silent break. Text such as React's error-page URLs isn't loaded, so it's counted but allowed.

**LNK-6: Live crawl as a logged-in user (Blocker)**
On the VM, the audit adds a temporary login named `kbaudit-<random>` with a random password. Then it checks the following:
- `/` returns the page, and every script and stylesheet it refers to returns 200.
- `/documents`, `/settings` and an unknown page return the app, which shows its own "not found" page.
- For every indexed document, `/documents/<name>` and `/api/documents/<name>` return 200.
- `/api/status`, `conversation`, `suggestions`, `settings`, `jobs/current` and `health` return 200 with JSON.
- `/api/no-such-route` returns 404.

Pass: all of the above, and the temporary login is gone afterwards (SEC-5 also fails if it's left behind). At audit: 17 checks on staging (1 document) and 15 on production (no documents).

**LNK-7: Deployment links (Blocker)**
Pass:
- The release URL `https://github.com/manideep-vibecodes/KB/releases/download/<version>/kb-<version>.tgz` exists and its SHA-256 matches. The VM refuses the deploy otherwise (SEC-13).
- The README's CI and license badges resolve (part of LNK-2).
