#!/usr/bin/env bash
# Install or update the KB web app on a Linux VM as its own systemd service.
# Never touches other deployments (for example /opt/kb and kb.service).
#
# Usage (as root):  install-vm.sh <release.tgz> <full commit SHA> [name] [port]
#   release.tgz : `git archive` of the commit, with web/dist built by `npm ci && npm run build`
#                 and web/node_modules removed (see deployment/02-during-deployment-checks.md).
#   name        : service, user and folder name (default kb-staging)
#   port        : localhost port (default 8001)
#
# Layout:
#   /opt/<name>         code and .venv, owned by root, read-only to the service
#   /var/lib/<name>     the only writable folder (files, index, index.tmp, cache, kb)
#   /etc/<name>/kb.env  GEMINI_API_KEY, root-only (systemd reads it before dropping privileges)
#   /etc/<name>/users   login names and password hashes, readable by the service (deployment/kb-user.sh)
# The data folders live in one directory because the app moves files from .index.tmp
# to .index with os.replace, which fails across separate ReadWritePaths mounts.
set -euo pipefail
TGZ=${1:?release tarball}; COMMIT=${2:?commit SHA}; NAME=${3:-kb-staging}; PORT=${4:-8001}
[[ "$NAME" =~ ^kb-[a-z0-9-]+$ ]] || { echo "name must look like kb-<something>"; exit 1; }
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || { echo "give the full 40-character commit SHA"; exit 1; }
APP=/opt/$NAME; DATA=/var/lib/$NAME; ETC=/etc/$NAME

id "$NAME" &>/dev/null || useradd --system --home-dir "$APP" --no-create-home --shell /usr/sbin/nologin "$NAME"
systemctl stop "$NAME" 2>/dev/null || true

# Data folder (kept across updates).
install -d -m 700 -o "$NAME" -g "$NAME" "$DATA"
for n in files index index.tmp cache kb; do install -d -m 700 -o "$NAME" -g "$NAME" "$DATA/$n"; done

# Code: replaced on every install; data links are recreated.
install -d -m 750 -o root -g "$NAME" "$APP"
find "$APP" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
tar -xzf "$TGZ" -C "$APP" --no-same-owner --exclude=./files --exclude=./.index --exclude=./.cache --exclude=./.kb --exclude=./.env
for d in files .index .index.tmp .cache .kb; do ln -sfn "$DATA/${d#.}" "$APP/$d"; done
chown -R root:"$NAME" "$APP"
find "$APP" -type d -exec chmod 750 {} + ; find "$APP" -type f -exec chmod 640 {} +
echo "$COMMIT" > "$APP/DEPLOYED_COMMIT"; chmod 644 "$APP/DEPLOYED_COMMIT"

# Virtual environment, installed only from the hash-pinned lock (DUR-2).
python3 -m venv "$APP/.venv"
"$APP/.venv/bin/pip" install -q --no-cache-dir --require-hashes --no-deps --only-binary=:all: -r "$APP/requirements.lock"
"$APP/.venv/bin/pip" check
chown -R root:"$NAME" "$APP/.venv"; chmod -R g-w,o-rwx "$APP/.venv"

# Secret file (DUR-5): created empty once; the operator adds the key.
# The folder is readable by the service group for the users file; kb.env stays root-only.
install -d -m 750 -o root -g "$NAME" "$ETC"
if [[ ! -f "$ETC/kb.env" ]]; then
  install -m 600 -o root -g root /dev/null "$ETC/kb.env"
  printf '%s\n' "# Add the Gemini key, then: sudo systemctl start $NAME" 'GEMINI_API_KEY=' >> "$ETC/kb.env"
fi
chmod 600 "$ETC/kb.env"; chown root:root "$ETC/kb.env"

# Login (PRE-18): with no users, the app refuses every request until one is added.
if [[ ! -f "$ETC/users" ]]; then
  install -m 640 -o root -g "$NAME" /dev/null "$ETC/users"
fi
chmod 640 "$ETC/users"; chown root:"$NAME" "$ETC/users"

cat > /etc/systemd/system/$NAME.service <<UNIT
[Unit]
Description=Knowledge base $NAME (commit ${COMMIT:0:7})
After=network-online.target
Wants=network-online.target

[Service]
User=$NAME
Group=$NAME
WorkingDirectory=$APP
EnvironmentFile=$ETC/kb.env
Environment=OMP_NUM_THREADS=1 PYTHONDONTWRITEBYTECODE=1 KB_ALLOWED_HOSTS=127.0.0.1,localhost KB_USERS_FILE=$ETC/users
# DUR-4 and DUR-6: localhost only, one worker, no reload.
ExecStart=$APP/.venv/bin/python -m uvicorn server.app:app --host 127.0.0.1 --port $PORT --workers 1
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
StateDirectory=$NAME
StateDirectoryMode=0700
ReadWritePaths=$DATA
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=true
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable "$NAME" >/dev/null 2>&1
if grep -qE '^GEMINI_API_KEY=.+' "$ETC/kb.env"; then systemctl start "$NAME"; echo "started $NAME"; else echo "add the key to $ETC/kb.env, then start $NAME"; fi
echo "installed $COMMIT as $NAME on 127.0.0.1:$PORT"
[[ -s "$ETC/users" ]] && grep -qv '^#' "$ETC/users" || echo "no logins yet: sudo bash $APP/deployment/kb-user.sh $NAME add <name>"
