# shellcheck shell=bash disable=SC2154  # runs after remote-common.sh, which defines the helpers and variables
# Security audit and live link check on the VM: deployment/01a-security-audit.md and 01b-link-checks.md.
# Runs after remote-common.sh, as root, via /usr/local/sbin/kbgha-run. It changes nothing,
# except a temporary login for the LNK-6 crawl, which it removes before it ends.
# Arguments: <service name> <port> <environment> <version|current> <pre|post>
#   pre  - before a deploy: target-environment checks (capacity, coexistence, SSH, network, soak)
#   post - after a deploy, or any time: everything, including the logged-in crawl
NAME=${1:-}; PORT=${2:-}; ENVIRONMENT=${3:-}; VERSION=${4:-}; PHASE=${5:-post}

valid_name "$NAME" || finish failed "bad service name '$NAME'"
valid_port "$PORT" || finish failed "bad port '$PORT'"
[[ $VERSION == current ]] && VERSION=$(installed_version "/opt/$NAME")
[[ $VERSION =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || finish failed "bad version '$VERSION'"
[[ $PHASE == pre || $PHASE == post ]] || finish failed "phase must be pre or post"
APP=/opt/$NAME; DATA=/var/lib/$NAME; ETC=/etc/$NAME; BASE="http://127.0.0.1:$PORT"
INSTALLED=0; [[ -d $APP ]] && INSTALLED=1

# ---------------------------------------------------------------- target environment (both phases)
# PRE-33: capacity.
free_gb=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
mem_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
if (( free_gb >= 2 && mem_mb >= 1024 )); then
  check PRE-33 Blocker pass "${free_gb} GB disk and ${mem_mb} MB memory free"
else
  check PRE-33 Blocker fail "only ${free_gb} GB disk / ${mem_mb} MB memory free (need 2 GB / 1024 MB)"
fi
if ss -ltnH "sport = :$PORT" | grep -q . && ! systemctl is-active --quiet "$NAME"; then
  check PRE-33b Blocker fail "port $PORT is used by something other than $NAME"
else
  check PRE-33b Blocker pass "port $PORT is free or used by $NAME"
fi

# PRE-32: the Python the lock was compiled for.
pyv=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')
[[ $pyv == 3.12 ]] && check PRE-32 Blocker pass "VM Python is 3.12, as requirements.lock expects" \
                   || check PRE-32 Blocker fail "VM Python is $pyv; requirements.lock is compiled for 3.12"

# PRE-38: shared VM. Our names and ports must not collide with the other team's kb.
other=$(systemctl is-active kb 2>/dev/null || true)
kb_port=$(systemctl show kb -p ExecStart --value 2>/dev/null | grep -oE -- '--port [0-9]+' | awk '{print $2}')
if [[ $NAME != kb && $PORT != "${kb_port:-8000}" ]]; then
  check PRE-38 Blocker pass "$NAME:$PORT doesn't collide with kb:${kb_port:-8000} (kb is ${other:-absent}); nothing of kb's is read or changed"
else
  check PRE-38 Blocker fail "$NAME:$PORT collides with the other team's kb"
fi

# SEC-7: network exposure. Our port on localhost only, and no proxy forwards to it.
if ss -ltnH "sport = :$PORT" | awk '{print $4}' | grep -qvE '^(127\.0\.0\.1|\[::1\]):'; then
  check SEC-7 Blocker fail "port $PORT listens beyond localhost"
elif command -v nginx >/dev/null && nginx -T 2>/dev/null | grep -qE "proxy_pass\s+https?://(127\.0\.0\.1|localhost|\[::1\]):$PORT\b"; then
  check SEC-7 Blocker fail "nginx forwards public traffic to port $PORT"
else
  public=$(ss -ltnH | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|\[::ffff:127)' | sed -E 's/.*:([0-9]+)$/\1/' | sort -un | paste -sd, -)
  check SEC-7 Blocker pass "port $PORT is localhost-only and no proxy forwards to it (public ports on the VM: ${public:-none}, not ours)"
fi

# SEC-8: SSH and the deploy key.
sshd_cfg=$(sshd -T 2>/dev/null)
ak=/var/lib/kbgha/.ssh/authorized_keys
bad_keys=$(grep -cvE '^restrict,command="sudo /usr/local/sbin/kbgha-run \\"\$SSH_ORIGINAL_COMMAND\\"" ssh-ed25519 ' "$ak" 2>/dev/null || true)
sudo_rule=$(cat /etc/sudoers.d/kbgha 2>/dev/null)
if grep -qx 'passwordauthentication no' <<<"$sshd_cfg" && grep -qx 'permitrootlogin no' <<<"$sshd_cfg" \
   && [[ ${bad_keys:-0} == 0 && -s $ak && $sudo_rule == "kbgha ALL=(root) NOPASSWD: /usr/local/sbin/kbgha-run" ]]; then
  check SEC-8 Blocker pass "no SSH passwords or root login; the deploy key is restricted to kbgha-run"
else
  check SEC-8 Blocker fail "SSH or deploy-key restrictions changed (unrestricted keys: ${bad_keys:-?})"
fi

# PRE-37: production follows staging (pre phase only).
if [[ $PHASE == pre && $ENVIRONMENT == production ]]; then
  sv=$(installed_version /opt/kb-staging)
  since=$(systemctl show kb-staging -p ActiveEnterTimestamp --value)
  errors=$(journalctl -u kb-staging --since "@$(date -d "$since" +%s)" --no-pager 2>/dev/null | grep -cE 'Traceback|ERROR' || true)
  if [[ $sv == "$VERSION" && ${errors:-0} == 0 ]]; then
    check PRE-37 Blocker pass "staging runs $VERSION with no errors in its log since $since"
  else
    check PRE-37 Blocker fail "staging runs $sv (want $VERSION) with ${errors:-?} error line(s) in its log"
  fi
fi

if [[ $PHASE == pre || $INSTALLED == 0 ]]; then
  [[ $BLOCKER_FAILED == 1 ]] && finish audit-failed "a target-environment Blocker failed"
  finish audited "target environment ready for $VERSION ($PHASE)"
fi

# ---------------------------------------------------------------- installed service (post phase)
# SEC-5: logins.
users=$(grep -vE '^\s*(#|$)' "$ETC/users" 2>/dev/null)
perm=$(stat -c '%a %U:%G' "$ETC/users" 2>/dev/null)
weak=$(awk -F'[:$]' 'NF && $2 != "pbkdf2_sha256" || $3 < 600000 {print $1}' <<<"$users" | paste -sd, -)
leftover=$(cut -d: -f1 <<<"$users" | grep -E '^(check|ci|test|tmp|kbaudit)' | paste -sd, -)
count=$(grep -c . <<<"$users" || true)
unit_env=$(systemctl show "$NAME" -p Environment --value)
if [[ $perm == "640 root:$NAME" && -z $weak && -z $leftover && $count -ge 1 && $unit_env == *"KB_USERS_FILE=$ETC/users"* ]]; then
  check SEC-5 Blocker pass "$count login(s), PBKDF2 with 600,000+ rounds, file $perm, no test users"
else
  check SEC-5 Blocker fail "users file '$perm', $count user(s), weak: '${weak}', test users: '${leftover}'"
fi

# SEC-9: systemd hardening.
score=$(systemd-analyze security "$NAME" 2>/dev/null | tail -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)
if [[ -n $score ]] && awk "BEGIN {exit !($score <= 5.0)}"; then
  check SEC-9 Blocker pass "systemd exposure score $score (5.0 or lower)"
else
  check SEC-9 Blocker fail "systemd exposure score ${score:-unknown} (must be 5.0 or lower)"
fi

# SEC-10: permissions on code, secret and backups.
envp=$(stat -c '%a %U:%G' "$ETC/kb.env")
writable=$(find "$APP" -xdev \( -perm -g+w -o -perm -o+w \) ! -type l 2>/dev/null | head -3 | paste -sd, -)
owner=$(stat -c '%U' "$APP")
open_backups=$(find /var/backups -maxdepth 1 -name "$NAME-*" -perm -o+r 2>/dev/null | head -3 | paste -sd, -)
if [[ $envp == "600 root:root" && -z $writable && $owner == root && -z $open_backups ]]; then
  check SEC-10 Blocker pass "kb.env 600 root; code read-only to the service; backups not world-readable"
else
  check SEC-10 Blocker fail "kb.env '$envp', code owner '$owner', writable: '$writable', open backups: '$open_backups'"
fi

# SEC-15: data at rest.
open_data=$(find "$DATA" -xdev \( -perm -o+r -o -perm -g+r \) ! -type l 2>/dev/null | head -3 | paste -sd, -)
[[ $(stat -c '%a %U' "$DATA") == "700 $NAME" && -z $open_data ]] \
  && check SEC-15 Blocker pass "documents, index and cache are private to $NAME" \
  || check SEC-15 Blocker fail "data folder $(stat -c '%a %U' "$DATA"); readable by others: '$open_data'"

# SEC-14: no secrets in logs.
leaks=$(journalctl -u "$NAME" --no-pager 2>/dev/null | grep -ciE 'AIza[0-9A-Za-z_-]{20}|authorization:|pbkdf2_sha256\$' || true)
leaks2=$(grep -ciE 'AIza|pbkdf2' /var/log/kbgha.log 2>/dev/null || true)
[[ ${leaks:-0} == 0 && ${leaks2:-0} == 0 ]] \
  && check SEC-14 Blocker pass "no key, password hash or Authorization header in the service or deploy logs" \
  || check SEC-14 Blocker fail "possible secrets in logs: journal $leaks, kbgha.log $leaks2"

# SEC-16: security headers on the live app.
hdrs=$(curl -sI "$BASE/api/health")
missing=""
for want in "content-security-policy: default-src 'self'" "img-src 'self' data:" "connect-src 'self'" "frame-ancestors 'none'" \
            "x-frame-options: deny" "x-content-type-options: nosniff" "referrer-policy: no-referrer"; do
  grep -qiF -- "$want" <<<"$hdrs" || missing+=" [$want]"
done
[[ -z $missing ]] && check SEC-16 Blocker pass "CSP, frame, type-sniffing and referrer headers as required" \
                  || check SEC-16 Blocker fail "missing:$missing"

# SEC-6: only /api/health answers without login, and it says nothing else.
health=$(curl -s "$BASE/api/health")
if python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if set(d)=={"ok","index_ready","job_running","job_error"} and all(isinstance(v,bool) for v in d.values()) else 1)' "$health"; then
  check SEC-6 Blocker pass "/api/health returns four true/false values only"
else
  check SEC-6 Blocker fail "/api/health returns more than expected"
fi

# ---------------------------------------------------------------- LNK-6 and PRE-36: crawl as a temporary user
AUDIT_USER="kbaudit-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
AUDIT_PW=$(head -c 24 /dev/urandom | base64 | tr -d '/+=')
cleanup() { bash "$APP/deployment/kb-user.sh" "$NAME" remove "$AUDIT_USER" >/dev/null 2>&1 || true; }
trap cleanup EXIT
printf '%s\n' "$AUDIT_PW" | bash "$APP/deployment/kb-user.sh" "$NAME" add "$AUDIT_USER" --password-stdin >/dev/null
sleep 1
crawl=$(AUDIT_USER=$AUDIT_USER AUDIT_PW=$AUDIT_PW BASE=$BASE python3 - <<'PY'
import base64, json, os, re, urllib.error, urllib.parse, urllib.request
base = os.environ["BASE"]
auth = "Basic " + base64.b64encode(f"{os.environ['AUDIT_USER']}:{os.environ['AUDIT_PW']}".encode()).decode()
def get(path):
    req = urllib.request.Request(base + path, headers={"Authorization": auth})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:   # nosec B310 - localhost only
            return r.status, r.headers.get("content-type", ""), r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("content-type", ""), e.read()
bad, ok = [], 0
def expect(path, status=200, ctype=None):
    global ok
    s, ct, body = get(path)
    if s != status or (ctype and ctype not in ct):
        bad.append(f"{path} -> {s} {ct}")
    else:
        ok += 1
    return body
html = expect("/", 200, "text/html").decode()
for ref in re.findall(r'(?:src|href)="(/[^"]+)"', html):
    expect(ref, 200)
for page in ("/documents", "/settings", "/no-such-page"):
    expect(page, 200, "text/html")          # the UI handles its own routes and "not found"
docs = json.loads(expect("/api/documents", 200, "json") or b"{}").get("documents", [])
for d in docs:
    q = urllib.parse.quote(d["name"], safe="")
    expect(f"/documents/{q}", 200, "text/html")
    expect(f"/api/documents/{q}", 200, "json")
for api in ("/api/status", "/api/conversation", "/api/suggestions", "/api/settings", "/api/jobs/current", "/api/health"):
    expect(api, 200, "json")
expect("/api/no-such-route", 404)
settings = json.loads(get("/api/settings")[2])
default = settings["values"]["llm_model"]
avail = {o["id"]: o.get("available") for o in settings["llm_options"]}
summary = f"{ok} pages, assets and API calls answered as expected ({len(docs)} documents)"
print(json.dumps({"ok": ok, "bad": bad, "docs": len(docs), "default": default, "available": avail, "summary": summary}))
PY
)
cleanup; trap - EXIT
left=$(grep -c "^$AUDIT_USER:" "$ETC/users" || true)
nbad=$(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["bad"]))' "$crawl" 2>/dev/null || echo error)
if [[ $nbad == 0 && $left == 0 ]]; then
  check LNK-6 Blocker pass "$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["summary"])' "$crawl"); temporary login removed"
else
  check LNK-6 Blocker fail "crawl problems: $(python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1])["bad"][:5]))' "$crawl" 2>/dev/null || echo "$crawl" | tail -3) (temporary login left: $left)"
fi

# PRE-36: the answer models the app offers work with this key (the app re-checks daily).
pre36=$(python3 - "$crawl" <<'PY'
import json, sys
d = json.loads(sys.argv[1]); av = d["available"]; default = d["default"]
fallback = "gemini-3.5-flash-lite"
dead = [m for m, a in av.items() if a is False]
if av.get(default) is not True or av.get(fallback) is not True:
    print(f"fail|default {default}={av.get(default)}, fallback {fallback}={av.get(fallback)}")
elif dead:
    print(f"warn|default and fallback work; unavailable to this key: {', '.join(dead)}")
else:
    print(f"pass|default {default} and fallback work; all {len(av)} offered models available")
PY
)
case ${pre36%%|*} in
  pass) check PRE-36 Blocker pass "${pre36#*|}" ;;
  warn) check PRE-36 Warning fail "${pre36#*|}" ;;
  *) check PRE-36 Blocker fail "${pre36#*|}" ;;
esac

[[ $BLOCKER_FAILED == 1 ]] && finish audit-failed "a security audit or link Blocker failed"
finish audited "$NAME passed the security audit and live link check"
