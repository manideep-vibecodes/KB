# 1a of 3: Pre-deployment security audit

Run this after [01-pre-deployment-checks.md](01-pre-deployment-checks.md) and before [01b-link-checks.md](01b-link-checks.md). The rules (Blocker, Warning, accepted risks and the results table) are in the pre-deployment file.

These checks are specific to this app and this VM: the HTTP Basic login, the per-user data, the localhost-only services next to another team's `kb` and its public nginx, the `kbgha` deploy key, and the GitHub Actions workflows.

## Where each check runs

| Where | How | Checks |
|---|---|---|
| CI and the Deploy workflow's first job | `deployment/ci/checks.sh` | SEC-1, 2, 3, 4, 6, 11 |
| The VM, before installing | `run-on-vm.sh audit <env> <version> pre` | SEC-7, 8 |
| The VM, after installing (and on demand: Actions → Rollback → audit) | `run-on-vm.sh audit <env> <version> post` | SEC-5 to 10, 14, 15, 16 |
| The Deploy workflow | `deploy.yml` | SEC-13 |
| A person with admin rights on the GitHub repo | by hand | SEC-12 |

The VM checks run as root through the deploy key's `audit` command, which only reads. The one exception is LNK-6 in [01b-link-checks.md](01b-link-checks.md), which adds a temporary login and removes it.

To run them by hand from a machine that can SSH to the VM:

```bash
sudo bash -c 'cat /usr/local/lib/kbgha/remote-common.sh /usr/local/lib/kbgha/remote-audit.sh > /tmp/a.sh; bash /tmp/a.sh kb-prod 8002 production current post; rm /tmp/a.sh'
```

## Code and repository

**SEC-1: No secrets anywhere in the history (Blocker)**
```bash
gitleaks git --no-banner --redact .
git ls-files | grep -E '(^|/)(kb\.env|users|kb\.htpasswd|.*deploy_key[^/]*|id_(rsa|ed25519)[^/]*)$'   # must print nothing
```
Pass: gitleaks reports nothing, and none of this project's secret files are tracked: a `kb.env` key file, a `users` login file, a deploy key or an SSH key.

Reviewed false positives go in `.gitleaksignore`, with the reason on the line above. At audit (v0.05), one is listed: the CI smoke test's throwaway login in v0.04.

**SEC-2: Static analysis (Blocker for High findings)**
```bash
bandit -r server core rag main.py config.py
```
Pass: no High findings. Every other finding is either fixed or marked `# nosec <id>`, with the reason on the line above.

At audit (v0.05):
- Passage IDs use MD5 with `usedforsecurity=False`, because they're IDs, not security.
- The two `assert`s that protected app state are now explicit checks. Python removes `assert`s when run with `-O`.

**SEC-3: Patterns this app must never use (Blocker)**
Pass: the Python code (`server`, `core`, `rag`, `main.py`, `config.py`) has none of the following:
- `pickle`, `eval(`, `exec(` or `__import__(`
- `shell=True`, `os.system(` or `os.popen(`
- `yaml.load(`

and the web UI (`web/src`) has none of:
- `dangerouslySetInnerHTML`, `rehype-raw` or `.innerHTML =`
- `eval(` or `new Function(`

Why: pickle files were removed in v0.04 (PRE-20), and answers are model output, which must never be inserted into the page as HTML.

**SEC-4: Path traversal (Blocker)**
Run against the real server in the CI smoke test.

Pass:
- `../` in a document name returns 404.
- `../`, `%2e%2e` and `..%2F` in page and asset paths never return `config.py`.
- An upload named `../../x.txt` is saved inside `files/` under a cleaned name.

**SEC-6: Nothing answers without a login except the health check (Blocker)**
Pass: with login on, `/api/health` returns exactly `ok`, `index_ready`, `job_running` and `job_error`, all true or false, and nothing else. Every other route returns 401 (POST-3).

**SEC-11: GitHub Actions can't be turned against the repo (Blocker)**
Pass, for every file in `.github/workflows/`:
- every `uses:` is pinned to a 40-character commit SHA, not a tag;
- there is a top-level `permissions:` block;
- `pull_request_target` isn't used;
- no `${{ inputs.* }}`, `${{ github.event.* }}` or `${{ github.head_ref }}` appears inside a `run:` script. Values reach scripts through `env:` only, so a crafted input can't become shell code.

**SEC-12: GitHub settings (Blocker; checked by a person)**
In the repo's **Settings**, confirm:
- **Environments → production:** "Required reviewers" lists at least one person, and deployments are limited to the `Staging` branch and `v*` tags. That review is what protects the deploy key.
- **Code security:** secret scanning and push protection are on, and Dependabot alerts are on.
- **Branches:** `main` requires a pull request and a passing CI check before merging.
- **Actions → General:** "Fork pull request workflows" requires approval for outside contributors.

**SEC-13: The release can be traced to its commit (Blocker)**
Pass:
- The Deploy workflow builds `kb-<version>.tgz` once and reuses it for later deployments.
- The VM accepts it only from this repository's GitHub Releases, and only with the SHA-256 the workflow computed (`vm-entry.sh`, `remote-deploy.sh`).
- The tag's commit is on `Staging` (DUR-1).

## The VM

**SEC-5: Logins (Blocker)**
Pass:
- `/etc/<service>/users` is `640 root:<service>` and has at least one user.
- Every hash is `pbkdf2_sha256` with at least 600,000 rounds.
- No user is named `check*`, `ci*`, `test*`, `tmp*` or `kbaudit*`. Those are left over from tests.
- The service unit sets `KB_USERS_FILE`.

**SEC-7: Network exposure (Blocker)**
Pass: the service listens on `127.0.0.1` only, and no nginx `proxy_pass` points at its port. The report lists the VM's public ports for the record.

At audit: 22, 80 and 443 are public. Ports 80 and 443 belong to the other team's nginx, which serves their `kb` on port 8000 with its own login. Our ports 8001 and 8002 aren't forwarded.

**SEC-8: SSH and the deploy key (Blocker)**
Pass:
- `sshd -T` shows `passwordauthentication no` and `permitrootlogin no`.
- Every line of `/var/lib/kbgha/.ssh/authorized_keys` starts with `restrict,command="sudo /usr/local/sbin/kbgha-run …"`.
- `/etc/sudoers.d/kbgha` allows that one script and nothing else.

**SEC-9: Service hardening (Blocker)**
```bash
systemd-analyze security <service>
```
Pass: the exposure score is 5.0 or lower. At audit: 4.3 for `kb-staging` and `kb-prod`.

**SEC-10: File permissions (Blocker)**
Pass:
- `/etc/<service>/kb.env` is `600 root:root`.
- `/opt/<service>` is owned by root, and nothing in it is group- or world-writable.
- No backup in `/var/backups/<service>-*` is world-readable.

**SEC-14: No secrets in logs (Blocker)**
Pass: neither the service's journal nor `/var/log/kbgha.log` contains a Gemini key, a password hash or an `Authorization:` header.

**SEC-15: Data at rest (Blocker)**
Pass: `/var/lib/<service>` is `700 <service>`, and nothing under it is readable by group or others. That covers the documents, removed documents, index, cache, settings and model status.

**SEC-16: Security headers on the live app (Blocker)**
Pass:
- The Content-Security-Policy includes `default-src 'self'`, `img-src 'self' data:`, `connect-src 'self'` and `frame-ancestors 'none'`.
- `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff` and `Referrer-Policy: no-referrer` are set.

HSTS stays a Warning (POST-10): the app is plain HTTP behind an SSH tunnel.

## Not covered

- The other team's `kb`, its nginx and its `kbdeploy` user are listed but never changed or judged. Their security is that team's.
- Azure-level settings (network security group, identity, backups of the VM disk) need Azure rights this audit doesn't have.
- No dynamic scanner (such as OWASP ZAP) and no penetration test is run.
