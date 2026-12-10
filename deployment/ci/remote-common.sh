#!/bin/bash
# shellcheck disable=SC2034  # variables here are used by remote-deploy.sh and remote-rollback.sh, run after this file
# Shared helpers for remote-deploy.sh and remote-rollback.sh.
# The workflows concatenate this file with one of them and run the result on the VM
# as root through `az vm run-command invoke`. Output lines starting with CHECK| and
# RESULT= are parsed by deployment/ci/run-on-vm.sh.
set -uo pipefail
export LC_ALL=C

BACKUP_ROOT=/var/backups
KEEP_BACKUPS=3
BLOCKER_FAILED=0

check() {  # id severity pass|fail reason
  echo "CHECK|$1|$2|$3|$4"
  if [[ $3 == fail && $2 == Blocker ]]; then BLOCKER_FAILED=1; fi
}

finish() {  # result message
  echo "RESULT=$1"
  echo "MESSAGE=$2"
  exit 0
}

valid_name() { [[ $1 =~ ^kb-[a-z0-9-]+$ ]]; }    # never "kb" (another team's service)
valid_port() { [[ $1 =~ ^[0-9]{4,5}$ ]] && (( $1 >= 1024 && $1 <= 65535 )); }

installed_version() {  # prints "v0.03" or "unknown"
  local dir=$1
  if [[ -f $dir/VERSION ]]; then awk '{print $1; exit}' "$dir/VERSION"
  elif [[ -f $dir/DEPLOYED_COMMIT ]]; then cut -c1-7 "$dir/DEPLOYED_COMMIT"
  else echo unknown; fi
}

# Backups are /var/backups/<name>-<version>[-<UTC time>][-replaced], newest first.
list_backups() {
  local name=$1
  ls -1dt "$BACKUP_ROOT/$name"-v* "$BACKUP_ROOT/$name"-unknown* 2>/dev/null || true
}

backup_current() {  # name [suffix] -> prints the backup path
  local name=$1 suffix=${2:-} app=/opt/$1 dest
  [[ -d $app ]] || return 0
  dest="$BACKUP_ROOT/$name-$(installed_version "$app")-$(date -u +%Y%m%dT%H%M%SZ)$suffix"
  cp -a "$app" "$dest"
  echo "$dest"
}

prune_backups() {  # keep the newest KEEP_BACKUPS regular backups; "-replaced" ones count too
  local name=$1
  list_backups "$name" | tail -n +$((KEEP_BACKUPS + 1)) | while read -r old; do
    [[ $old == "$BACKUP_ROOT/$name-"* ]] && rm -rf -- "$old" && echo "pruned $old"
  done
}

restore() {  # name backup_dir
  local name=$1 src=$2
  systemctl stop "$name"
  rm -rf -- "/opt/$name"
  cp -a "$src" "/opt/$name"
  systemctl start "$name"
}

wait_ready() {  # port; up to 90 s
  local port=$1
  for _ in $(seq 1 90); do
    curl -fs -o /dev/null "http://127.0.0.1:$port/api/health" && return 0
    sleep 1
  done
  return 1
}

# DUR-9 and the production-safe post-deployment checks, run on the VM itself.
post_checks() {  # name port expected_version
  local name=$1 port=$2 want=$3 base="http://127.0.0.1:$2" got code
  if ! wait_ready "$port"; then
    check DUR-9 Blocker fail "/api/health did not answer within 90 s"
    journalctl -u "$name" -n 15 --no-pager 2>/dev/null | tail -15
    return
  fi
  if curl -fs "$base/api/health" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(1 if d.get("job_error") else 0)'; then
    check DUR-9 Blocker pass "the app answers, with no indexing error"
  else
    check DUR-9 Blocker fail "the app reports an indexing error"
  fi

  # POST-3: nothing but the health check answers without a login.
  local p bad=""
  for p in /api/status /api/conversation /api/documents /api/settings /; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$base$p")
    [[ $code == 401 || $code == 503 ]] || bad+=" $p=$code"
  done
  [[ -z $bad ]] && check POST-3 Blocker pass "every route needs a login" \
                || check POST-3 Blocker fail "answered without login:$bad"

  got=$(installed_version "/opt/$name")
  [[ $got == "$want" ]] && check VERSION Blocker pass "running $got" \
                        || check VERSION Blocker fail "expected $want, found $got"

  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Origin: https://evil.example' "$base/api/cache/clear")
  [[ $code == 403 ]] && check POST-1 Blocker pass "cross-site POST returns 403" \
                     || check POST-1 Blocker fail "cross-site POST returned $code"

  code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "$base/api/status")
  [[ $code == 400 || $code == 403 ]] && check POST-2 Blocker pass "unknown Host returns $code" \
                                     || check POST-2 Blocker fail "unknown Host returned $code"

  local e d1 d2 k
  e=$(curl -s "$base/.env" | grep -c GEMINI_API_KEY)
  d1=$(curl -s -o /dev/null -w '%{http_code}' "$base/api/docs")
  d2=$(curl -s -o /dev/null -w '%{http_code}' "$base/api/openapi.json")
  k=$(curl -s "$base/" | grep -ciE 'AIza|GEMINI_API_KEY')
  [[ $e == 0 && $d1 =~ ^(401|404|503)$ && $d2 =~ ^(401|404|503)$ && $k == 0 ]] \
    && check POST-6 Blocker pass "no .env, no API docs, no key in the page" \
    || check POST-6 Blocker fail ".env hits $e, docs $d1, openapi $d2, key hits $k"

  local hdrs missing=""
  hdrs=$(curl -sI "$base/")
  for h in strict-transport-security content-security-policy x-content-type-options x-frame-options referrer-policy; do
    grep -qi "^$h:" <<<"$hdrs" || missing+=" $h"
  done
  [[ -z $missing ]] && check POST-10 Warning pass "all five security headers set" \
                    || check POST-10 Warning fail "missing:$missing"

  if ss -ltnH "sport = :$port" | grep -qvE '127\.0\.0\.1:|\[::1\]:'; then
    check DUR-4 Blocker fail "port $port listens beyond localhost"
  else
    check DUR-4 Blocker pass "port $port listens on localhost only"
  fi
}
