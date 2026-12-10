# shellcheck shell=bash disable=SC2154  # runs after remote-common.sh, which defines the helpers and variables
# Deploy a release on the VM. Runs after remote-common.sh, as root, via /usr/local/sbin/kbgha-run.
# Arguments: <release URL> <sha256> <full commit SHA> <service name> <port> <version>
URL=${1:-}; SHA256=${2:-}; COMMIT=${3:-}; NAME=${4:-}; PORT=${5:-}; VERSION=${6:-}

valid_name "$NAME" || finish failed "bad service name '$NAME' (must be kb-<something>)"
valid_port "$PORT" || finish failed "bad port '$PORT'"
[[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || finish failed "bad commit SHA"
[[ $SHA256 =~ ^[0-9a-f]{64}$ ]] || finish failed "bad sha256"
[[ $VERSION =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || finish failed "bad version '$VERSION'"
[[ $URL =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases/download/ ]] || finish failed "bad release URL"

# The port must be free, or already used by this same service.
if ss -ltnH "sport = :$PORT" | grep -q . && ! systemctl is-active --quiet "$NAME"; then
  finish failed "port $PORT is already used by something other than $NAME"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/release.tgz" "$URL" || finish failed "could not download the release"
echo "$SHA256  $WORK/release.tgz" | sha256sum -c --quiet - || finish failed "release checksum mismatch"
tar -xzf "$WORK/release.tgz" -O ./deployment/install-vm.sh >"$WORK/install-vm.sh" || finish failed "installer missing from the release"

PREVIOUS=""
if [[ -d /opt/$NAME ]]; then
  PREVIOUS=$(backup_current "$NAME")
  echo "backed up $(installed_version "/opt/$NAME") to $PREVIOUS"
fi

if ! bash "$WORK/install-vm.sh" "$WORK/release.tgz" "$COMMIT" "$NAME" "$PORT" 2>&1 | tail -5; then
  [[ -n $PREVIOUS ]] && restore "$NAME" "$PREVIOUS"
  finish failed "install-vm.sh failed; previous version restored"
fi

# A first install has no key yet (PRE-5 / DUR-5): the operator adds it on the VM.
if ! grep -qE '^GEMINI_API_KEY=.+' "/etc/$NAME/kb.env"; then
  finish needs-key "installed $VERSION but not started: add GEMINI_API_KEY to /etc/$NAME/kb.env on the VM, then run: sudo systemctl start $NAME"
fi

post_checks "$NAME" "$PORT" "$VERSION"

if [[ $BLOCKER_FAILED == 1 ]]; then
  if [[ -n $PREVIOUS ]]; then
    restore "$NAME" "$PREVIOUS"
    if wait_ready "$PORT"; then
      finish rolled-back "a post-deployment Blocker failed; rolled back to $(installed_version "/opt/$NAME")"
    fi
    finish failed "a post-deployment Blocker failed and the rollback didn't come up; check the VM"
  fi
  systemctl stop "$NAME"
  finish failed "a post-deployment Blocker failed on a first install; the service is stopped"
fi

prune_backups "$NAME"
finish deployed "$VERSION ($COMMIT) is live as $NAME on 127.0.0.1:$PORT"
