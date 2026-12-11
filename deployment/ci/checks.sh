#!/usr/bin/env bash
# Automated pre-deployment checks from deployment/01-pre-deployment-checks.md.
# Used by .github/workflows/ci.yml and .github/workflows/deploy.yml.
#
# Run from the project root, after the Python packages from requirements.lock are
# installed in the active environment and Node.js is on PATH.
#
# Environment:
#   TARGET          ci | staging | production   (production makes PRE-19 a Blocker)
#   ACCEPTED_RISKS  comma-separated check IDs the person deploying accepts, e.g. "PRE-20,PRE-21"
#   PIP_AUDIT       path to a pip-audit executable (optional; PRE-9 is skipped without it)
#   BANDIT          path to a bandit executable (optional; SEC-2 is skipped without it)
#   GITLEAKS        path to a gitleaks executable (optional; SEC-1 is skipped without it)
#   LINK_ONLINE     1 to fetch the external URLs in the docs (LNK-2)
#   VERSION         the version being deployed (PRE-31); defaults to the newest tag
#
# Prints one line per check and writes a Markdown table to $GITHUB_STEP_SUMMARY when set.
# Exits 1 when any Blocker fails and its ID isn't in ACCEPTED_RISKS.
set -uo pipefail

TARGET=${TARGET:-ci}
ACCEPTED=",$(echo "${ACCEPTED_RISKS:-}" | tr -d ' ' | tr '[:lower:]' '[:upper:]'),"
ROWS=()
BLOCKED=0

record() {  # id severity pass|fail|warn|manual reason
  local id=$1 sev=$2 ok=$3 reason=$4 result
  if [[ $ok == pass ]]; then result=pass
  elif [[ $ok == manual ]]; then result="needs a person"
  elif [[ $ok == warn ]]; then result="warning"
  elif [[ $sev == Blocker ]]; then
    if [[ $ACCEPTED == *",$id,"* ]]; then result="accepted risk"
    else result=FAIL; BLOCKED=1; fi
  else result="warning"; fi
  ROWS+=("| $id | $sev | $result | $reason |")
  printf '%-7s %-8s %-15s %s\n' "$id" "$sev" "$result" "$reason"
}

# ------------------------------------------------------------------ repository
# PRE-1: no secrets in the repository (needs full history: fetch-depth 0).
# Scans the whole repository, which is public.
ROOT=$(git rev-parse --show-toplevel)
mapfile -t REVS < <(git -C "$ROOT" rev-list --all)
if git -C "$ROOT" ls-files | grep -qE '(^|/)\.env$'; then
  record PRE-1 Blocker fail ".env is tracked by git"
elif git -C "$ROOT" grep -qIE 'AIza[0-9A-Za-z_-]{30,}|sk-[A-Za-z0-9]{20,}|ghp_[A-Za-z0-9]{30,}|-----BEGIN [A-Z ]*PRIVATE KEY' "${REVS[@]}" -- 2>/dev/null; then
  record PRE-1 Blocker fail "a key-shaped string is in the git history"
else
  record PRE-1 Blocker pass "no .env tracked; no key patterns in history"
fi

record PRE-2 Blocker manual "confirm everything in the public repo may be public"
record PRE-3 Blocker manual "confirm the upstream code may be redistributed (licence or permission)"

if git ls-files | grep -qE '(^|/)__pycache__/|\.pyc$'; then
  record PRE-4 Warning fail "compiled Python files are tracked"
else
  record PRE-4 Warning pass "no .pyc files tracked"
fi

record PRE-5 Blocker manual "the target's key is dedicated, has a budget alert, and is not in a copied .env"
record PRE-6 Blocker manual "the documents may be sent to Google; the key is on a paid tier"

# ------------------------------------------------------------------ supply chain
if [[ -f requirements.lock ]] && grep -q -- '--hash=sha256:' requirements.lock; then
  record PRE-7 Blocker pass "requirements.lock has hashes and is what gets installed"
else
  record PRE-7 Blocker fail "requirements.lock is missing or has no hashes"
fi

pre8=$(python - <<'EOF'
import re
need = {"pypdf": (6, 21, 4), "python-multipart": (0, 0, 31), "fastapi": (0, 109, 1)}
found = {}
for line in open("requirements.lock"):
    m = re.match(r"^([A-Za-z0-9_.-]+)==([0-9][0-9.]*)", line)
    if m:
        found[m.group(1).lower().replace("_", "-")] = m.group(2)
bad = []
for name, floor in need.items():
    v = found.get(name)
    if v is None:
        bad.append(f"{name} missing")
    elif tuple(int(x) for x in v.split(".")[:3]) < floor:
        bad.append(f"{name}=={v}")
print("; ".join(bad))
EOF
)
if [[ -z $pre8 ]]; then record PRE-8 Blocker pass "pypdf, python-multipart and fastapi meet the minimums"
else record PRE-8 Blocker fail "below minimum: $pre8"; fi

if [[ -n ${PIP_AUDIT:-} ]]; then
  # GHSA-w8v5-vhqr-4h9v (diskcache pickle) has no fix; PRE-21 covers it.
  if out=$("$PIP_AUDIT" -r requirements.lock --require-hashes --disable-pip --progress-spinner off \
            --ignore-vuln GHSA-w8v5-vhqr-4h9v 2>&1); then
    record PRE-9 Blocker pass "pip-audit: no known vulnerabilities (diskcache advisory handled by PRE-21)"
  else
    echo "$out" | tail -20
    record PRE-9 Blocker fail "pip-audit reported vulnerabilities; see the log"
  fi
else
  record PRE-9 Blocker manual "pip-audit not available in this run"
fi

if grep -qiE '^sentence-transformers==' requirements.lock; then
  record PRE-12 Warning fail "sentence-transformers is in the lock"
else
  record PRE-12 Warning pass "sentence-transformers is not installed"
fi

# PRE-13: build the web app from its lockfile only.
pre13=pass; why13="npm ci, npm audit (high+) and the build succeeded; lockfile unchanged"
( cd web && npm ci --no-audit --no-fund --ignore-scripts >/dev/null ) || { pre13=fail; why13="npm ci failed"; }
if [[ $pre13 == pass ]] && ! git diff --quiet -- web/package-lock.json; then pre13=fail; why13="npm ci changed package-lock.json"; fi
if [[ $pre13 == pass ]] && ! ( cd web && npm audit --omit=dev --audit-level=high ); then pre13=fail; why13="npm audit found High or Critical issues"; fi
if [[ $pre13 == pass ]] && ! ( cd web && npm run build >/dev/null ); then pre13=fail; why13="the web build failed"; fi
record PRE-13 Blocker $pre13 "$why13"

pre14=$(cd web && python - <<'EOF'
import json
pk = json.load(open("package-lock.json"))["packages"]
bad = [k for k, v in pk.items() if k and not v.get("resolved", "").startswith("https://registry.npmjs.org/")]
bad += [k for k, v in pk.items() if k and not v.get("integrity")]
# Allowed: fsevents (macOS only) and core-js (its postinstall only prints a funding
# message; allowed by the person deploying for v0.08). Every install here uses
# --ignore-scripts, so neither script runs.
bad += [k for k, v in pk.items() if v.get("hasInstallScript") and k not in ("node_modules/fsevents", "node_modules/core-js")]
print(", ".join(sorted(set(bad))))
EOF
)
if [[ -z $pre14 ]]; then record PRE-14 Blocker pass "all npm packages from registry.npmjs.org with checksums; no install scripts"
else record PRE-14 Blocker fail "unexpected npm entries: $pre14"; fi

record PRE-15 Blocker manual "upstream changes since the last deployment were reviewed"

# ------------------------------------------------------------------ code
if grep -q 'sec-fetch-site' server/app.py && grep -q 'UNSAFE_METHODS' server/app.py; then
  record PRE-16 Blocker pass "cross-site guard present (tested in the smoke test)"
else
  record PRE-16 Blocker fail "no cross-site guard in server/app.py"
fi
if grep -qE 'TrustedHostMiddleware|ALLOWED_HOSTS' server/app.py; then
  record PRE-17 Blocker pass "Host check present (tested in the smoke test)"
else
  record PRE-17 Blocker fail "no Host check in server/app.py"
fi

# The server binds to 127.0.0.1 (DUR-4), so the "Blocker if exposed" checks are Warnings.
if grep -q 'KB_USERS_FILE' server/auth.py && grep -q 'KB_USERS_FILE=' deployment/install-vm.sh; then
  record PRE-18 Warning fail "login on every route (tested below), but no admin role: every user can change settings"
else
  record PRE-18 Warning fail "no login; acceptable only while the server stays on localhost"
fi
pre19_sev=Warning; [[ $TARGET == production ]] && pre19_sev=Blocker
if grep -q 'def _session' server/kb.py && grep -q '"user": user' server/kb.py; then
  record PRE-19 $pre19_sev pass "conversation, history and cached answers are kept per user"
else
  record PRE-19 $pre19_sev fail "conversation, history and cache are shared by everyone"
fi

if grep -rqnE 'pickle\.loads?\(' core server rag; then
  record PRE-20 Blocker fail "core/ loads the index with pickle"
else
  record PRE-20 Blocker pass "indexes are saved and loaded as JSON"
fi
if grep -rq 'JSONDisk' core server; then
  record PRE-21 Warning pass "the cache stores JSON"
else
  record PRE-21 Warning fail "diskcache pickles values; .cache is private local storage (mode 700)"
fi

if grep -qE "disallowedElements|img\(" web/src/pages/Ask.jsx; then
  record PRE-22 Blocker pass "answers don't render images"
else
  record PRE-22 Blocker fail "Ask.jsx may render images from answers"
fi
record PRE-23 Warning fail "no body-size limit; acceptable only on localhost"
record PRE-24 Warning fail "PDF parsing has no time or memory limit"
record PRE-25 Warning fail "no rate limits; acceptable only on localhost"
if grep -q 'docs_url=None' server/app.py && grep -q 'openapi_url=None' server/app.py; then
  record PRE-26 Warning pass "API docs are off"
else
  record PRE-26 Warning fail "API docs are served"
fi
if grep -q 'msg\[:200\]' server/kb.py; then
  record PRE-27 Warning fail "raw error text is returned to the browser"
else
  record PRE-27 Warning pass "errors are not returned raw"
fi

execstart=$(grep -E '^ExecStart=' deployment/install-vm.sh)
if [[ $execstart == *"--workers 1"* && $execstart != *"--reload"* ]]; then
  record PRE-28 Blocker pass "the service runs one worker without --reload"
else
  record PRE-28 Blocker fail "install-vm.sh doesn't pin --workers 1"
fi
if [[ $execstart == *"--host 127.0.0.1"* ]]; then
  record DUR-4 Blocker pass "the service listens on 127.0.0.1 only"
else
  record DUR-4 Blocker fail "install-vm.sh doesn't bind to 127.0.0.1"
fi

# ------------------------------------------------------------------ security audit (01a)
# SEC-1: full-history secret scan with gitleaks, plus this project's own secret files.
leaked=$(git -C "$ROOT" ls-files | grep -E '(^|/)(kb\.env|users|kb\.htpasswd|.*deploy_key[^/]*|id_(rsa|ed25519)[^/]*)$' | grep -v '^deployment/kb-user\.sh$' | head -3 | paste -sd, -)
if [[ -n $leaked ]]; then
  record SEC-1 Blocker fail "secret-type files are tracked: $leaked"
elif [[ -n ${GITLEAKS:-} ]]; then
  if "$GITLEAKS" git --no-banner --redact --log-level warn "$ROOT" >/tmp/gitleaks.out 2>&1; then
    record SEC-1 Blocker pass "gitleaks found no secrets in ${#REVS[@]} commits; no key, users or kb.env files tracked"
  else
    tail -15 /tmp/gitleaks.out
    record SEC-1 Blocker fail "gitleaks reported possible secrets; see the log"
  fi
else
  record SEC-1 Blocker manual "gitleaks not available in this run; no key, users or kb.env files tracked"
fi

# SEC-2: Bandit static analysis. Any High finding fails; Low and Medium are listed.
if [[ -n ${BANDIT:-} ]]; then
  bandit_all=$("$BANDIT" -q -r server core rag main.py config.py -f custom --msg-template '{severity} {test_id} {relpath}:{line}' 2>/dev/null)
  highs=$(grep -c '^HIGH' <<<"$bandit_all" || true)
  others=$(grep -c . <<<"$bandit_all" || true)
  [[ -n $bandit_all ]] && echo "$bandit_all"
  if [[ ${highs:-0} == 0 ]]; then
    record SEC-2 Blocker pass "Bandit: no High findings ($others finding(s) in total)"
  else
    record SEC-2 Blocker fail "Bandit: $highs High finding(s)"
  fi
else
  record SEC-2 Blocker manual "bandit not available in this run"
fi

# SEC-3: code patterns this app must never use.
py_bad=$(grep -rnE '\bpickle\.|\beval\(|\bexec\(|shell=True|yaml\.load\(|os\.system\(|os\.popen\(|__import__\(' server core rag main.py config.py 2>/dev/null | head -5)
ui_bad=$(grep -rnE 'dangerouslySetInnerHTML|rehype-?raw|rehypeRaw|\.innerHTML\s*=|\beval\(|new Function\(' web/src 2>/dev/null | head -5)
if [[ -z $py_bad && -z $ui_bad ]]; then
  record SEC-3 Blocker pass "no pickle, eval/exec, shell=True, unsafe YAML or raw HTML in the code"
else
  echo "$py_bad"; echo "$ui_bad"
  record SEC-3 Blocker fail "forbidden pattern(s) found; see the log"
fi

# SEC-11: GitHub Actions safety.
sec11=$(python - "$ROOT/.github/workflows" <<'EOF'
import pathlib, re, sys
problems = []
for f in sorted(pathlib.Path(sys.argv[1]).glob("*.yml")):
    lines = f.read_text(encoding="utf-8").splitlines()
    text = "\n".join(lines)
    if "pull_request_target" in text:
        problems.append(f"{f.name}: uses pull_request_target")
    if not re.search(r"^permissions:", text, re.M):
        problems.append(f"{f.name}: no top-level permissions")
    for n, line in enumerate(lines, 1):
        m = re.search(r"uses:\s*([^\s#]+)", line)
        if m and not re.search(r"@[0-9a-f]{40}$", m.group(1)):
            problems.append(f"{f.name}:{n}: {m.group(1)} is not pinned to a commit")
    run_indent = None
    for n, line in enumerate(lines, 1):
        stripped = line.lstrip(); indent = len(line) - len(stripped)
        if run_indent is not None and stripped and indent <= run_indent:
            run_indent = None
        if re.match(r"(- )?run:\s*[|>]", stripped):
            run_indent = indent
            continue
        if (run_indent is not None or re.match(r"(- )?run:\s*\S", stripped)) and re.search(r"\$\{\{\s*(inputs|github\.event|github\.head_ref)", line):
            problems.append(f"{f.name}:{n}: workflow input pasted into a script")
print("\n".join(problems))
EOF
)
if [[ -z $sec11 ]]; then
  record SEC-11 Blocker pass "actions pinned to commits, least permissions, no pull_request_target, no inputs pasted into scripts"
else
  echo "$sec11"
  record SEC-11 Blocker fail "$(grep -c . <<<"$sec11") workflow problem(s); see the log"
fi

# ------------------------------------------------------------------ release and state (PRE-31, 32, 35)
want_version=${VERSION:-$(git -C "$ROOT" tag --list 'v*' --sort=-v:refname | head -1)}
if [[ -z $want_version ]]; then
  record PRE-31 Warning warn "no version tag yet"
elif grep -qE "^\| \*\*$want_version\*\* \|" README.md; then
  record PRE-31 Blocker pass "$want_version has an entry in the README's Versions table"
else
  record PRE-31 Blocker fail "$want_version is missing from the README's Versions table"
fi

pre32=$(python - <<'EOF'
import re
pins = {}
for line in open("requirements.lock"):
    m = re.match(r"^([A-Za-z0-9_.-]+)==", line)
    if m:
        pins[m.group(1).lower().replace("_", "-")] = True
missing = []
for line in open("requirements-deploy.in"):
    line = line.split("#")[0].strip()
    if line:
        name = re.split(r"[<>=!~\[ ;]", line)[0].lower().replace("_", "-")
        if name not in pins:
            missing.append(name)
head = open("requirements.lock").read(400)
py = re.search(r"Python (\d+\.\d+)", head)
print(("missing: " + ", ".join(missing)) if missing else "", "|", py.group(1) if py else "?")
EOF
)
if [[ ${pre32%%|*} =~ ^\ *$ && ${pre32##*| } == 3.12 ]]; then
  record PRE-32 Blocker pass "every package in requirements-deploy.in is pinned in requirements.lock (built for Python 3.12)"
else
  record PRE-32 Blocker fail "requirements.lock is out of date: ${pre32}"
fi

pre35=$(GEMINI_API_KEY=unused python - <<'EOF'
from config import cfg
from server import settings as S
llms = {c["id"] for c in S.LLM_CHOICES}
embs = {c["id"] for c in S.EMBEDDING_CHOICES}
bad = []
if S.DEFAULTS["llm_model"] not in llms: bad.append(f"default model {S.DEFAULTS['llm_model']} is not offered")
if cfg.fallback_llm_model not in llms: bad.append(f"fallback {cfg.fallback_llm_model} is not offered")
if S.DEFAULTS["embedding_model"] not in embs: bad.append(f"embedding model {S.DEFAULTS['embedding_model']} is not offered")
for k, (lo, hi) in S.INT_RANGES.items():
    if not lo <= S.DEFAULTS[k] <= hi: bad.append(f"default {k}={S.DEFAULTS[k]} is outside {lo}-{hi}")
print("; ".join(bad))
EOF
)
if [[ -z $pre35 ]]; then
  record PRE-35 Blocker pass "default, fallback and embedding models are offered; every default is within its limits"
else
  record PRE-35 Blocker fail "$pre35"
fi

# ------------------------------------------------------------------ link checks (01b)
link_args=(); [[ ${LINK_ONLINE:-0} == 1 ]] && link_args+=(--online)
link_out=$(python deployment/ci/link-check.py "${link_args[@]}" 2>&1)
grep -v '^RESULT ' <<<"$link_out"
while read -r _ id status reason; do
  sev=Blocker; [[ $id == LNK-2 ]] && sev=Warning
  record "$id" "$sev" "$status" "$reason"
done < <(grep '^RESULT ' <<<"$link_out")

# ------------------------------------------------------------------ smoke test
# Start the real server with a dummy key and run the offline versions of POST-1, 2, 6 and 10.
SMOKE_DIR=$(mktemp -d)
PORT=18765
( GEMINI_API_KEY=ci-dummy-not-a-real-key KB_ALLOWED_HOSTS=127.0.0.1,localhost \
  python -m uvicorn server.app:app --host 127.0.0.1 --port $PORT --workers 1 >"$SMOKE_DIR/server.log" 2>&1 ) &
SERVER_PID=$!
up=0
for _ in $(seq 1 60); do
  if curl -fs -o /dev/null "http://127.0.0.1:$PORT/api/status"; then up=1; break; fi
  sleep 1
done
if [[ $up == 1 ]]; then
  base="http://127.0.0.1:$PORT"
  c1=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Origin: https://evil.example' "$base/api/cache/clear")
  c1b=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Sec-Fetch-Site: cross-site' "$base/api/cache/clear")
  [[ $c1 == 403 && $c1b == 403 ]] && record POST-1 Blocker pass "cross-site POST returns 403" \
                                   || record POST-1 Blocker fail "cross-site POST returned $c1 / $c1b"
  c2=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "$base/api/status")
  [[ $c2 == 400 || $c2 == 403 ]] && record POST-2 Blocker pass "unknown Host returns $c2" \
                                  || record POST-2 Blocker fail "unknown Host returned $c2"
  env_hits=$(curl -s "$base/.env" | grep -c GEMINI_API_KEY)
  d1=$(curl -s -o /dev/null -w '%{http_code}' "$base/api/docs")
  d2=$(curl -s -o /dev/null -w '%{http_code}' "$base/api/openapi.json")
  key_hits=$(curl -s "$base/" | grep -ciE 'AIza|GEMINI_API_KEY')
  [[ $env_hits == 0 && $d1 == 404 && $d2 == 404 && $key_hits == 0 ]] \
    && record POST-6 Blocker pass "no .env, no API docs, no key in the page" \
    || record POST-6 Blocker fail ".env hits $env_hits, docs $d1, openapi $d2, key hits $key_hits"
  hdrs=$(curl -sI "$base/")
  missing=""
  for h in strict-transport-security content-security-policy x-content-type-options x-frame-options referrer-policy; do
    grep -qi "^$h:" <<<"$hdrs" || missing+=" $h"
  done
  [[ -z $missing ]] && record POST-10 Warning pass "all five security headers set" \
                    || record POST-10 Warning fail "missing:$missing"

  # SEC-4: path traversal through document names, page paths and upload names.
  t1=$(curl -s -o /dev/null -w '%{http_code}' "$base/api/documents/..%2F..%2Fconfig.py")
  t2=$(curl -s --path-as-is "$base/../../config.py" | grep -c 'class Config')
  t3=$(curl -s "$base/%2e%2e/%2e%2e/config.py" | grep -c 'class Config')
  t4=$(curl -s "$base/assets/..%2F..%2F..%2Fconfig.py" | grep -c 'class Config')
  printf 'x' >"$SMOKE_DIR/t.txt"
  curl -s -o /dev/null -F "files=@$SMOKE_DIR/t.txt;filename=../../sec4-escape.txt" "$base/api/documents"
  escaped=0; [[ -e ../sec4-escape.txt || -e ../../sec4-escape.txt ]] && escaped=1
  rm -f files/sec4-escape.txt
  if [[ $t1 == 404 && $t2 == 0 && $t3 == 0 && $t4 == 0 && $escaped == 0 ]]; then
    record SEC-4 Blocker pass "../ in document names, page paths and upload names never reaches files outside the app"
  else
    record SEC-4 Blocker fail "traversal: doc $t1, page $t2, encoded $t3, assets $t4, upload escaped $escaped"
  fi
else
  tail -20 "$SMOKE_DIR/server.log"
  record SMOKE Blocker fail "the server didn't start with a dummy key"
fi
kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null

# Same server with login on (POST-3): nothing but /api/health answers without a valid login.
USERS="$SMOKE_DIR/users"
CI_USER=ci-user; CI_PW=$(python -c "import secrets; print(secrets.token_urlsafe(18))")   # throwaway, this run only
python -m server.users --file "$USERS" add "$CI_USER" --password-stdin <<<"$CI_PW" >/dev/null
( GEMINI_API_KEY=ci-dummy-not-a-real-key KB_ALLOWED_HOSTS=127.0.0.1,localhost KB_USERS_FILE="$USERS" \
  python -m uvicorn server.app:app --host 127.0.0.1 --port $PORT --workers 1 >"$SMOKE_DIR/server2.log" 2>&1 ) &
SERVER_PID=$!
up=0
for _ in $(seq 1 60); do
  if curl -fs -o /dev/null "http://127.0.0.1:$PORT/api/health"; then up=1; break; fi
  sleep 1
done
if [[ $up == 1 ]]; then
  base="http://127.0.0.1:$PORT"; bad=""
  for p in /api/status /api/conversation /api/documents /api/settings /; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$base$p")
    [[ $code == 401 ]] || bad+=" $p=$code"
  done
  health=$(curl -s "$base/api/health")
  if python -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if set(d)=={"ok","index_ready","job_running","job_error"} and all(isinstance(v,bool) for v in d.values()) else 1)' "$health"; then
    record SEC-6 Blocker pass "only /api/health answers without login, with four true/false values"
  else
    record SEC-6 Blocker fail "/api/health without login returned: $health"
  fi
  basic() { printf 'Authorization: Basic %s' "$(printf '%s:%s' "$1" "$2" | base64 | tr -d '\n')"; }
  wrong=$(curl -s -o /dev/null -w '%{http_code}' -H "$(basic "$CI_USER" "not-$CI_PW")" "$base/api/status")
  right=$(curl -s -o /dev/null -w '%{http_code}' -H "$(basic "$CI_USER" "$CI_PW")" "$base/api/status")
  if [[ -z $bad && $wrong == 401 && $right == 200 ]]; then
    record POST-3 Blocker pass "every route needs a login; a wrong password gets 401, the right one 200"
  else
    record POST-3 Blocker fail "without login:$bad; wrong password $wrong; right password $right"
  fi
else
  tail -20 "$SMOKE_DIR/server2.log"
  record POST-3 Blocker fail "the server didn't start with login on"
fi
kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null
rm -rf "$SMOKE_DIR"

# ------------------------------------------------------------------ report
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    echo "### Automated pre-deployment checks ($TARGET)"
    echo
    echo "Accepted risks: \`${ACCEPTED_RISKS:-none}\`"
    echo
    echo "| ID | Severity | Result | Reason |"
    echo "|---|---|---|---|"
    printf '%s\n' "${ROWS[@]}"
  } >>"$GITHUB_STEP_SUMMARY"
fi

if [[ $BLOCKED == 1 ]]; then
  echo "A Blocker failed. Fix it, or accept it by ID in ACCEPTED_RISKS."
  exit 1
fi
echo "No unaccepted Blocker failed."
