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
#
# Prints one line per check and writes a Markdown table to $GITHUB_STEP_SUMMARY when set.
# Exits 1 when any Blocker fails and its ID isn't in ACCEPTED_RISKS.
set -uo pipefail

TARGET=${TARGET:-ci}
ACCEPTED=",$(echo "${ACCEPTED_RISKS:-}" | tr -d ' ' | tr '[:lower:]' '[:upper:]'),"
ROWS=()
BLOCKED=0

record() {  # id severity pass|fail reason
  local id=$1 sev=$2 ok=$3 reason=$4 result
  if [[ $ok == pass ]]; then result=pass
  elif [[ $ok == manual ]]; then result="needs a person"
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
bad += [k for k, v in pk.items() if v.get("hasInstallScript") and k != "node_modules/fsevents"]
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
else
  tail -20 "$SMOKE_DIR/server.log"
  record SMOKE Blocker fail "the server didn't start with a dummy key"
fi
kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null

# Same server with login on (POST-3): nothing but /api/health answers without a valid login.
USERS="$SMOKE_DIR/users"
python -m server.users --file "$USERS" add ci-user --password-stdin <<<"ci-password-not-secret" >/dev/null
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
  wrong=$(curl -s -o /dev/null -w '%{http_code}' -u ci-user:wrong-password "$base/api/status")
  right=$(curl -s -o /dev/null -w '%{http_code}' -u ci-user:ci-password-not-secret "$base/api/status")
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
