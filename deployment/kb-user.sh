#!/usr/bin/env bash
# Manage logins for a deployed knowledge base. Run on the VM as root.
#
#   sudo bash /opt/<name>/deployment/kb-user.sh <name> add <user>      # prints a new random password once
#   sudo bash /opt/<name>/deployment/kb-user.sh <name> remove <user>
#   sudo bash /opt/<name>/deployment/kb-user.sh <name> list
#
# "add" on an existing user sets a new password. The app picks up changes without a restart.
set -euo pipefail
NAME=${1:?service name, e.g. kb-prod}; shift
[[ "$NAME" =~ ^kb-[a-z0-9-]+$ ]] || { echo "name must look like kb-<something>"; exit 1; }
APP=/opt/$NAME; FILE=/etc/$NAME/users
[[ -x "$APP/.venv/bin/python" ]] || { echo "$NAME is not installed"; exit 1; }
cd "$APP"
PYTHONDONTWRITEBYTECODE=1 "$APP/.venv/bin/python" -m server.users --file "$FILE" "$@"
chown root:"$NAME" "$FILE"; chmod 640 "$FILE"
