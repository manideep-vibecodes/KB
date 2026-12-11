# ProductionRAG hybrid retrieval

## Deploying

Before deploying this project to any environment (staging included), run the checks in [deployment/](deployment/) in this order:

1. [deployment/01-pre-deployment-checks.md](deployment/01-pre-deployment-checks.md): before anything is deployed. It also holds the rules that apply to every checklist.
   - [deployment/01a-security-audit.md](deployment/01a-security-audit.md): the security audit (SEC checks).
   - [deployment/01b-link-checks.md](deployment/01b-link-checks.md): the link checks (LNK checks).
2. [deployment/02-during-deployment-checks.md](deployment/02-during-deployment-checks.md): while deploying.
3. [deployment/03-post-deployment-checks.md](deployment/03-post-deployment-checks.md): once the new version is live.

- A failed **Blocker** check stops the deployment. Report it, and continue only if the person deploying explicitly accepts that specific risk by its check ID.
- Finish every deployment with the final report described at the end of the post-deployment file.
- Never use `run.sh` to deploy, never copy `.env`, `.index/`, `.cache/` or `.kb/` to a target, and never expose the server beyond localhost without login in front of it.
- Run the post-deployment checks marked "staging only" on staging, never on production.
- The GitHub Actions workflows (CI, Deploy, Rollback) automate part of these checks. See [deployment/04-github-actions.md](deployment/04-github-actions.md). The same rules apply: accepted risks are named by ID on each Deploy run, and the manual checks still need a person.
