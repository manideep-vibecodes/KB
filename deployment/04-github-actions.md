# GitHub Actions: CI, deploy and rollback

Three workflows live in `.github/workflows/`. Nothing deploys automatically: deployments and rollbacks run only when someone starts them, and production waits for a reviewer's approval.

| Workflow | Starts on | What it does |
|---|---|---|
| **CI** (`ci.yml`) | Every push and pull request, every Monday, or by hand | Runs the automated pre-deployment checks and a smoke test of the real server. Never deploys. |
| **Deploy** (`deploy.yml`) | By hand: Actions → Deploy → Run workflow | Checks a version tag, builds its release file once, then installs it on the VM. Runs the post-deployment checks and rolls back by itself if a Blocker fails. |
| **Rollback** (`rollback.yml`) | By hand: Actions → Rollback → Run workflow | Lists the backups on the VM, or restores one and re-runs the post-deployment checks. |

The scripts behind them are in [deployment/ci/](ci/):

| Script | Purpose |
|---|---|
| `checks.sh` | Automated PRE, SEC and LNK checks plus a smoke test of the real server |
| `link-check.py` | LNK-1 to LNK-5: links between documents, UI → API, UI → UI, the built bundle |
| `remote-audit.sh` | Installed on the VM: the security audit and LNK-6 live crawl (read-only except a temporary login) |
| `run-on-vm.sh` | Connects to the VM over SSH, sends the command's arguments and reports the results |
| `vm-entry.sh` | Installed on the VM as `/usr/local/sbin/kbgha-run`: the only command the deploy key can run |
| `remote-common.sh`, `remote-deploy.sh`, `remote-rollback.sh` | Installed on the VM in `/usr/local/lib/kbgha/`: the deploy and rollback steps |
| `setup-ssh-deploy.sh` | One-time setup on the VM: the `kbgha` user, its key and the scripts above |

## How a deployment works

1. **Checks.** The tag must point at a commit on `Staging` (DUR-1). `checks.sh` runs every automatable check in [01-pre-deployment-checks.md](01-pre-deployment-checks.md):
   - It installs the Python packages from `requirements.lock` with hashes and runs pip-audit.
   - It runs `npm ci`, `npm audit` and the web build.
   - It searches the code for the known issues.
   - It starts the server with a dummy key and runs POST-1, 2, 6 and 10 against it.

   A failed Blocker stops the run unless you name its ID in **accepted_risks**.
2. **Build.** The release file `kb-<version>.tgz` is built the same way as a manual release:
   - `git archive`, then `npm ci` and the build, without `node_modules`, `.env` or local data.
   - It's attached to the GitHub Release for that tag.

   Later deployments of the same version reuse that exact file, so production gets the same bytes staging was tested with.
3. **Deploy.** GitHub connects to the VM over SSH as the user `kbgha`. That key can run only `/usr/local/sbin/kbgha-run`, through sudo. GitHub sends just the arguments (environment, version, checksum, commit) and never code. The VM decides which service each environment means (`staging` → `kb-staging` on 8001, `production` → `kb-prod` on 8002), and then:
   - Downloads the release file, only from this repository's GitHub Releases, and checks its SHA-256.
   - Saves the running version to `/var/backups/<service>-<version>-<time>` and keeps the newest 3 backups.
   - Runs `deployment/install-vm.sh` from inside the release.
   - Runs DUR-4, DUR-9, POST-1, POST-2, POST-6 and POST-10 on the VM, and checks that the expected version is running.
   - If a Blocker fails, restores the backup it just made.

Port 22 on the VM must stay reachable from GitHub's runners. If SSH is ever limited to certain IP addresses, deployments stop working.

#### What the deploy key can and can't do

| It can | It can't |
|---|---|
| `deploy <staging\|production> <version> <sha256> <commit>` | Open a shell, run any other command, or use port forwarding (`restrict` in `authorized_keys`) |
| `rollback <env> [backup]`, `list <env>` and `audit <env> <version\|current> <pre\|post>` | Touch any other service, including `kb`, which belongs to another team |
| Install a release published in this repository's GitHub Releases | Install anything from anywhere else, or a file whose checksum differs |

Each command is logged in `/var/log/kbgha.log` on the VM, and only one deploy or rollback runs at a time.

Checks that need a person still need one:
- PRE-2, 3, 5, 6 and 15: tick **manual_checks_confirmed**. Production refuses to run without it.
- The staging-only POST-7, 8, 9, 11 and 12.
- DUR-8: build the index after a first install.
- The final report.

The run's summary page lists the result of every check.

### Known Blockers

As of v0.04, no automated Blocker fails. The previous failures are fixed:
- PRE-19: conversations, history and cached answers are now kept per user.
- PRE-20: indexes are now saved as JSON.

PRE-18 (there's a login, but no admin role) and PRE-21 (the pickled cache, which is private local storage) remain Warnings.

## Which versions it can deploy

The Deploy workflow can only deploy tags that include `deployment/ci/`, which means **v0.04 onwards**. v0.03 and earlier were deployed by hand, and their backups on the VM can still be restored with Rollback.

## One-time setup

### 1. The VM: a deploy user and key (done 2026-12-10)

You need admin rights inside the VM (sudo), but no Azure role. From a machine that can already SSH to the VM:

```bash
ssh-keygen -t ed25519 -N "" -C github-actions-kb-deploy -f gha_deploy_key        # never commit this
scp deployment/ci/{vm-entry.sh,remote-common.sh,remote-deploy.sh,remote-rollback.sh,setup-ssh-deploy.sh} <vm>:/tmp/kbgha/
ssh <vm> "sudo bash /tmp/kbgha/setup-ssh-deploy.sh /tmp/kbgha '$(cat gha_deploy_key.pub)'"
```

The script prints the VM's host key line for step 2. Re-run it after changing any of the scripts it installs. To rotate the key, re-run it with a new public key and replace the secret in GitHub.

### 2. GitHub: two environments

In the repo, go to **Settings → Environments** and create `staging` and `production`.

| Setting | staging | production |
|---|---|---|
| Required reviewers | optional | **at least one person** |
| Deployment branches and tags | `Staging` branch, tags `v*` | `Staging` branch, tags `v*` |
| Secret `VM_SSH_KEY` | the whole private key file `gha_deploy_key` | the same |
| Variable `VM_HOST` | the VM's IP address | the same |
| Variable `VM_SSH_KNOWN_HOSTS` | `<VM IP> ssh-ed25519 AAAA...` (from step 1) | the same |

The key is an environment secret, so production's copy is released to a run only after a reviewer approves it. `VM_SSH_KNOWN_HOSTS` pins the VM's identity: the connection fails if anything else answers at that address. The Gemini key is never given to GitHub.

Optionally, set a repository variable `CI_ACCEPTED_RISKS` to list open Blockers CI should tolerate (default: none).

### 3. The production key (first production deployment only)

The first Deploy to production installs `kb-prod` but can't start it, because there's no key yet. The run ends with a warning saying so. On the VM:

```bash
sudo nano /etc/kb-prod/kb.env        # set GEMINI_API_KEY=<the production key>
sudo systemctl start kb-prod
```

The key must be dedicated to production and have a budget alert (PRE-5). Add at least one login:

```bash
sudo bash /opt/kb-prod/deployment/kb-user.sh kb-prod add <name>     # prints a random password once
```

Then run Deploy again for the same version so the post-deployment checks run against the live service, and build the index from the approved documents (DUR-8).

## Running them

- **Deploy:** go to Actions → Deploy → Run workflow and fill in:
  - environment;
  - version, for example `v0.04`;
  - accepted_risks (empty unless a Blocker fails);
  - manual_checks_confirmed.

  For production, a reviewer then approves the run.
- **Roll back:** go to Actions → Rollback → Run workflow and choose an action.
  - With the action set to `list`, it shows the backups.
  - With `rollback` and no backup named, it restores the previous version.
  - With a backup named, such as `kb-prod-v0.04-20261215T101500Z`, it restores that one.

  The version being replaced is saved as `...-replaced`, so you can roll forward again by naming it.
- **Audit:** Actions → Rollback → Run workflow → action `audit`. This runs the security audit and live link check on the running version and changes nothing.
- **See a person's view:** it's still localhost only. Use the SSH tunnel in the main README.
