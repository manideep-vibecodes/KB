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
| `checks.sh` | Automated PRE checks plus a smoke test |
| `remote-common.sh` | Helpers used on the VM |
| `remote-deploy.sh` | Deploy steps run on the VM |
| `remote-rollback.sh` | Rollback steps run on the VM |
| `run-on-vm.sh` | Sends a script to the VM and reports its results |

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
3. **Deploy.** GitHub signs in to Azure with OIDC; no Azure password or key is stored in GitHub. It then uses `az vm run-command` to run `remote-deploy.sh` on the VM as root, which:
   - Downloads the release file and checks its SHA-256.
   - Saves the running version to `/var/backups/<service>-<version>-<time>` and keeps the newest 3 backups.
   - Runs `deployment/install-vm.sh` from inside the release.
   - Runs DUR-4, DUR-9, POST-1, POST-2, POST-6 and POST-10 on the VM, and checks that the expected version is running.
   - If a Blocker fails, restores the backup it just made.

No SSH port has to be open to GitHub.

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

### 1. Azure: an identity GitHub can sign in as

Run these once, as someone allowed to create app registrations and role assignments on the VM.

```bash
SUB=<subscription id>; RG=<resource group>; VM=<vm name>; REPO=manideep-vibecodes/KB
az ad app create --display-name kb-github-deploy --query appId -o tsv          # -> APP_ID
az ad sp create --id <APP_ID>

# Trust GitHub's OIDC tokens, but only for this repo's two environments.
for env in staging production; do
  az ad app federated-credential create --id <APP_ID> --parameters "{
    \"name\": \"github-$env\",
    \"issuer\": \"https://token.actions.githubusercontent.com\",
    \"subject\": \"repo:$REPO:environment:$env\",
    \"audiences\": [\"api://AzureADTokenExchange\"] }"
done

# Least privilege: read the VM and run commands on it, on this one VM only.
az role definition create --role-definition "{
  \"Name\": \"KB VM Run Command\",
  \"Actions\": [\"Microsoft.Compute/virtualMachines/read\",
                \"Microsoft.Compute/virtualMachines/runCommand/action\",
                \"Microsoft.Compute/locations/operations/read\"],
  \"AssignableScopes\": [\"/subscriptions/$SUB/resourceGroups/$RG\"] }"
az role assignment create --assignee <APP_ID> --role "KB VM Run Command" \
  --scope "/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.Compute/virtualMachines/$VM"
```

Running commands on a VM is equivalent to root on it. Keep this identity limited to the one VM, and keep the production approval rule below in place.

### 2. GitHub: two environments

In the repo, go to **Settings → Environments** and create `staging` and `production`.

| Setting | staging | production |
|---|---|---|
| Required reviewers | optional | **at least one person** |
| Deployment branches and tags | `Staging` branch, tags `v*` | `Staging` branch, tags `v*` |
| Variable `AZURE_CLIENT_ID` | APP_ID | APP_ID |
| Variable `AZURE_TENANT_ID` | tenant id | tenant id |
| Variable `AZURE_SUBSCRIPTION_ID` | subscription id | subscription id |
| Variable `VM_RESOURCE_GROUP` | the VM's resource group | the VM's resource group |
| Variable `VM_NAME` | the VM's name | the VM's name |
| Variable `SERVICE_NAME` | `kb-staging` | `kb-prod` |
| Variable `SERVICE_PORT` | `8001` | `8002` |

These are plain variables, not secrets, because none of them grants access by itself. The Gemini key is never given to GitHub.

The service name must start with `kb-`. The scripts refuse to touch any other service, including `kb`, which belongs to another team.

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
- **See a person's view:** it's still localhost only. Use the SSH tunnel in the main README.
