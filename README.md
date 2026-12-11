# Knowledge Base: Hybrid RAG with BM25 + FAISS

[![CI](https://github.com/manideep-vibecodes/KB/actions/workflows/ci.yml/badge.svg?branch=Staging)](https://github.com/manideep-vibecodes/KB/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Ask questions about your own PDF and text documents and get answers grounded in them, with the passages each answer came from.

Retrieval combines **semantic search** (FAISS over Gemini embeddings) with **keyword search** (BM25), merges the two lists with **Reciprocal Rank Fusion**, and reranks the result before Google Gemini writes the answer.

You can use it two ways:

- **Web app**: a React UI served by a FastAPI backend. Upload documents, ask questions, see the evidence, and tune settings.
- **CLI**: a terminal chat (`main.py`) for quick experiments.

---

## Features

- **Hybrid retrieval**: FAISS (meaning) and BM25 (exact words) run in parallel and are fused with RRF, so a question finds the right passage whether it matches by wording or by meaning.
- **Reranking without extra API calls**: candidates are re-scored by cosine similarity against the question, using embeddings already stored in the index.
- **Fast answers with automatic fallback**: the default model is Gemini 3.5 Flash Lite, about 1–2 seconds end to end. If you pick a larger model and it writes nothing within 10 seconds, or fails, the app answers with Flash Lite instead and says so.
- **Streaming answers with evidence**: the answer appears as it is written, and the passages it used are shown underneath.
- **Document management**: upload, re-index, and delete PDF and `.txt` files (up to 25 MB each) from the browser.
- **Live settings**: change the model, chunking, retrieval depth, reranking, memory, cache, and system prompt from the Settings page. No restart is needed.
- **Conversation memory**: follow-up questions keep the last few turns of context.
- **Query cache**: repeated questions are answered from a disk cache with a configurable lifetime.
- **Login and private conversations**: when turned on, the browser asks for a username and password before showing anything. Each user gets their own conversation, history and answer cache.
- **Safe by default**: binds to localhost, rejects cross-site requests and unknown Host headers, sets strict security headers, and never serves the API key.

---

## How it works

```
 PDF / TXT ──► Document processor ──► chunks (512 tokens, 64 overlap)
                                            │
                       ┌────────────────────┴────────────────────┐
                       ▼                                         ▼
          FAISS vector store                              BM25 keyword index
     (Gemini embeddings, 3,072 dims)
                       │                                         │
                       └──────────────┬──────────────────────────┘
                                      ▼
                       Reciprocal Rank Fusion (k = 60)
                                      ▼
               Reranker (cosine similarity, stored vectors)
                                      ▼
            Gemini answer model  ◄── conversation memory + query cache
                                      ▼
                     Streamed answer + source passages
```

1. **Dense search**: the question is embedded once, and FAISS returns the 10 closest chunks.
2. **Sparse search**: BM25 returns the 10 chunks with the best keyword overlap.
3. **Fusion**: each chunk scores `Σ 1 / (k + rank)` across both lists, with `k = 60`.
4. **Rerank**: the fused candidates are re-scored against the question embedding, and the top 5 go to the model.
5. **Answer**: Gemini writes the answer from those passages and the recent conversation.

---

## Requirements

- Python 3.10+ (3.12 recommended; the deployment lock file is built for 3.12)
- Node.js 20+ and npm, to build the web UI
- A Google Gemini API key from [Google AI Studio](https://aistudio.google.com/app/apikey)

---

## Quick start: web app

```bash
git clone https://github.com/manideep-vibecodes/KB.git
cd KB

# 1. Python environment
python -m venv .venv
source .venv/bin/activate            # Windows: .venv\Scripts\activate
pip install -r requirements.txt -r requirements-server.txt

# 2. API key (never commit this file; it is in .gitignore)
echo "GEMINI_API_KEY=<your_api_key>" > .env

# 3. Build the web UI
cd web && npm ci && npm run build && cd ..

# 4. Start the server
python -m uvicorn server.app:app --host 127.0.0.1 --port 8000
```

Open **http://127.0.0.1:8000**, go to **Documents**, upload a PDF or text file, and ask a question on the **Ask** page.

On Linux and macOS, `./run.sh` does steps 3 and 4 for you, and rebuilds the UI when its sources change. It is for local development only, not deployment.

### Developing the UI

Run the API on port 8000 as above. Then, in another terminal:

```bash
cd web
npm run dev        # http://127.0.0.1:5173, with /api proxied to port 8000
```

---

## Quick start: CLI

```bash
pip install -r requirements.txt
python main.py                      # index everything in files/ and start chatting
python main.py doc1.pdf notes.txt   # index specific files
python main.py --force-reindex      # rebuild the index from scratch
python main.py --no-reranker        # skip the rerank step
python main.py --compare            # answer every question with and without reranking
```

| In-chat command | What it does |
|---|---|
| `quit` / `exit` | Leave the chat |
| `clear` | Forget the conversation so far |
| `cache` | Show cache statistics |
| `compare <question>` | Answer once with and once without reranking |
| `reranker on` / `reranker off` | Toggle reranking |

---

## Configuration

Defaults live in [config.py](config.py). The web app also saves overrides made on the Settings page to `.kb/settings.json`.

| Setting | Default | Notes |
|---|---|---|
| Answer model | `gemini-3.5-flash-lite` | Choices: 3.8 Flash, 3.5 Flash, 3.5 Flash Lite |
| Fallback model | `gemini-3.5-flash-lite` | Used when the chosen model is silent for 10 s or fails |
| Max answer tokens | 1024 | 256 – 8192 |
| Embedding model | `gemini-embedding-001` | Or `gemini-embedding-2`; both 3,072 dims |
| Chunk size / overlap | 512 / 64 tokens | Changing these requires re-indexing |
| Dense / sparse candidates | 10 / 10 | 1 – 50 each |
| After fusion | 10 | 1 – 100 |
| Passed to the model | 5 | 1 – 20 |
| RRF constant `k` | 60 | 1 – 200 |
| Rerank | on | |
| Memory window | 6 turns | 0 – 20 |
| Cache lifetime | 1 hour | Off, 15 min, 1 hour, or 1 day |

Changing the embedding model, chunk size, or overlap rebuilds the index, and the Settings page estimates the cost before you confirm.

### Environment variables

| Variable | Purpose |
|---|---|
| `GEMINI_API_KEY` | Required. Read from `.env` or the environment. |
| `KB_ALLOWED_HOSTS` | Comma-separated Host names the server accepts. Default: `127.0.0.1,localhost`. |
| `KB_USERS_FILE` | Path to the users file. When set, every page and API call needs a login. Unset means no login (local development). |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Optional. Sends request traces (with the logged-in username) to SigNoz or another OpenTelemetry backend, for example `http://127.0.0.1:4318`. Unset means no tracing. See [server/telemetry.py](server/telemetry.py). |
| `POSTHOG_PROJECT_TOKEN` | Optional. Turns on PostHog session replay for this copy (all text masked, username attached). The browser sends to `/ingest`, which the proxy must forward to PostHog. Unset means PostHog is never loaded. See [web/src/analytics.js](web/src/analytics.js) and PRE-39. |
| `OTEL_SERVICE_NAME` | Name the traces are filed under, for example `kb-prod`. Default: `kb`. |

---

## Project structure

```
.
├── core/                     Retrieval building blocks
│   ├── document_processor.py   PDF/text loading and chunking
│   ├── embeddings.py           Gemini embedding client
│   ├── vector_store.py         FAISS store (search, stored-vector lookup)
│   ├── bm25_store.py           BM25 keyword index
│   ├── hybrid_search.py        Reciprocal Rank Fusion
│   ├── reranker.py             Cosine reranker
│   ├── cache.py                Disk query cache
│   └── memory.py               Sliding-window conversation memory
├── rag/pipeline.py           CLI pipeline that ties core/ together
├── server/                   FastAPI backend for the web app
│   ├── app.py                  Routes, request guard, security headers
│   ├── kb.py                   Indexing, retrieval, streaming answers, fallback
│   ├── settings.py             Settings defaults, limits, persistence
│   ├── auth.py                 Login (HTTP Basic) against the users file
│   ├── users.py                Add, remove and list users
│   └── evidence.py             Source passages shown with each answer
├── web/                      React + Vite frontend (Ask, Documents, Settings)
├── .github/                  CI, Deploy and Rollback workflows; Dependabot
├── deployment/               Deployment checklists, VM installer, CI/CD scripts (ci/)
├── files/                    Your documents (a sample PDF is included)
├── config.py                 Default hyperparameters
├── main.py                   CLI entry point
├── requirements.txt          RAG / CLI dependencies
├── requirements-server.txt   Web server dependencies
└── requirements.lock         Hash-pinned lock used for deployment
```

---

## API

The web UI uses these endpoints. All are under `/api`.

| Method | Path | Purpose |
|---|---|---|
| GET | `/status` | Index, model and job status |
| POST | `/ask` | Ask a question (streamed newline-delimited JSON) |
| GET | `/suggestions` | Suggested starter questions |
| GET / POST | `/conversation`, `/conversation/reset` | Read or clear the conversation |
| GET / POST | `/documents` | List or upload documents |
| GET / DELETE | `/documents/{name}` | Read or delete one document |
| POST | `/documents/{name}/reindex`, `/reindex` | Re-index one document or all of them |
| GET | `/jobs/current` | Progress of the running indexing job |
| GET / PUT | `/settings` | Read or change settings |
| POST | `/settings/estimate` | Estimate the cost of a settings change |
| POST | `/cache/clear` | Empty the query cache |

---

## Security

Anyone who can use the app can spend your Gemini credits, upload files and change settings. For that reason:

- **Login.** Set `KB_USERS_FILE` and the browser asks for a username and password, using its built-in pop-up (HTTP Basic). This covers every page and API call except `/api/health`, which only reports whether the app is up. Deployments made with `deployment/install-vm.sh` always turn it on.
  - Passwords are stored as PBKDF2-SHA256 hashes.
  - A wrong password waits one second before the reply.
  - Changes to the users file apply without a restart.

  Manage users with:

  ```bash
  python -m server.users --file <users file> add alice      # prints a random password once
  python -m server.users --file <users file> remove alice
  sudo bash /opt/kb-prod/deployment/kb-user.sh kb-prod add alice   # the same, on a deployed VM
  ```

  All logged-in users can manage documents and settings, because there are no admin roles yet. To log out, close the browser.

  Basic auth sends the password with every request, so use it only over localhost, an SSH tunnel or HTTPS.
- It binds to `127.0.0.1` and accepts only the Host names in `KB_ALLOWED_HOSTS`, which protects against DNS rebinding.
- State-changing requests from other sites are rejected (`Sec-Fetch-Site` and `Origin` checks).
- Responses carry a strict Content-Security-Policy and other security headers, and the API docs pages are turned off.
- Do **not** expose it to a network directly; it serves plain HTTP. To use it on a remote machine, reach it through an SSH tunnel:

  ```bash
  ssh -N -L 8000:127.0.0.1:8000 user@your-server
  ```

- Keep `.env` out of version control; it is already in `.gitignore`.

---

## Deployment

Deploy with [deployment/install-vm.sh](deployment/install-vm.sh), which installs the app as its own systemd service:

- The code goes in `/opt/<name>` (root-owned, read-only to the service).
- The data goes in `/var/lib/<name>`.
- The API key goes in `/etc/<name>/kb.env`.
- Dependencies are installed only from the hash-pinned `requirements.lock`.

Before, during, and after every deployment, run the checklists in [deployment/](deployment/):

1. [01-pre-deployment-checks.md](deployment/01-pre-deployment-checks.md), then the [security audit](deployment/01a-security-audit.md) and the [link checks](deployment/01b-link-checks.md)
2. [02-during-deployment-checks.md](deployment/02-during-deployment-checks.md)
3. [03-post-deployment-checks.md](deployment/03-post-deployment-checks.md)

Never deploy with `run.sh`, and never copy `.env`, `.index/`, `.cache/` or `.kb/` to a server.

### CI/CD with GitHub Actions

The repository has three workflows. None of them deploys automatically.

- **CI** runs every automated check on each push and pull request, and weekly.
- **Deploy** installs a version tag on staging or production when started by hand. Production also needs a reviewer's approval. Deploy rolls back by itself if a post-deployment Blocker fails.
- **Rollback** lists the backups on the VM, or restores one.

Deploy and Rollback connect to the VM over SSH with a key that can run only one fixed script there. That script accepts just an environment, a version and a checksum, and installs only releases from this repository.

For the one-time VM and GitHub setup, see [deployment/04-github-actions.md](deployment/04-github-actions.md).

---

## Versions

| Version | Changes |
|---|---|
| **v0.08** | Optional PostHog session replay, on only where `POSTHOG_PROJECT_TOKEN` is set (production): bundled, sent through `/ingest` on the same site, all text and inputs masked, document names removed |
| **v0.07** | Traces carry the logged-in username (`enduser.id`), so SigNoz can filter requests by user; failed logins record no name |
| **v0.06** | Optional request tracing with OpenTelemetry for SigNoz (method, path, status and timing; no questions, answers or logins), off unless `OTEL_EXPORTER_OTLP_ENDPOINT` is set |
| **v0.05** | Pre-deployment security audit (SEC-1 to 16, with gitleaks and Bandit in CI) and link checks (LNK-1 to 7, including a logged-in crawl of the live app); release and target checks PRE-31 to 38; an `audit` action in the Rollback workflow; Bandit fixes |
| **v0.04** | Login pop-up with per-user conversations and cache; indexes saved as JSON instead of pickle (older indexes are rebuilt automatically); GitHub Actions CI, Deploy and Rollback workflows; project moved to the repository root; MIT license |
| **v0.03** | Answers in about 1–2 s: Flash Lite by default with automatic fallback, one embedding call per question, reranking from stored vectors, Gemini 2.5 Flash removed |
| **v0.02** | Font loading fixed under the Content-Security-Policy; VM installer added |
| **v0.01** | Server hardening (Host and cross-site checks, security headers) and hash-pinned dependency locks |

Each version is a git tag (`v0.01` … `v0.08`).

---

## License

Released under the [MIT License](LICENSE).
