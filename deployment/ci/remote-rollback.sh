# shellcheck shell=bash disable=SC2154  # runs after remote-common.sh, which defines the helpers and variables
# Roll back to a saved backup on the VM. Runs after remote-common.sh, as root, via /usr/local/sbin/kbgha-run.
# Arguments: <service name> <port> <list|rollback> [backup folder name]
# Without a backup name, it restores the newest backup whose version differs from the running
# one, skipping "-replaced" snapshots (those are what a rollback replaced; restore them by name).
NAME=${1:-}; PORT=${2:-}; MODE=${3:-}; WANT=${4:-}

valid_name "$NAME" || finish failed "bad service name '$NAME'"
valid_port "$PORT" || finish failed "bad port '$PORT'"
[[ $MODE == list || $MODE == rollback ]] || finish failed "mode must be list or rollback"
[[ -d /opt/$NAME ]] || finish failed "$NAME is not installed"

CURRENT=$(installed_version "/opt/$NAME")
echo "running: $CURRENT"
echo "backups (newest first):"
while read -r b; do
  [[ -n $b ]] && echo "BACKUP|$(basename "$b")|$(installed_version "$b")"
done < <(list_backups "$NAME")

[[ $MODE == list ]] && finish listed "running $CURRENT"

if [[ -n $WANT ]]; then
  [[ $WANT =~ ^$NAME-[A-Za-z0-9.-]+$ ]] || finish failed "backup name must start with $NAME-"
  TARGET="$BACKUP_ROOT/$WANT"
  [[ -d $TARGET ]] || finish failed "no backup named $WANT"
else
  TARGET=""
  while read -r b; do
    [[ -z $b || $b == *-replaced ]] && continue
    if [[ $(installed_version "$b") != "$CURRENT" ]]; then TARGET=$b; break; fi
  done < <(list_backups "$NAME")
  [[ -n $TARGET ]] || finish failed "no backup of an older version found"
fi

WANT_VERSION=$(installed_version "$TARGET")
REPLACED=$(backup_current "$NAME" -replaced)
echo "saved the running $CURRENT as $(basename "$REPLACED")"
restore "$NAME" "$TARGET"
post_checks "$NAME" "$PORT" "$WANT_VERSION"

if [[ $BLOCKER_FAILED == 1 ]]; then
  finish failed "rolled back to $WANT_VERSION but a check failed; $CURRENT is saved as $(basename "$REPLACED")"
fi
finish rolled-back "rolled back from $CURRENT to $WANT_VERSION ($(basename "$TARGET")); $CURRENT is saved as $(basename "$REPLACED")"
