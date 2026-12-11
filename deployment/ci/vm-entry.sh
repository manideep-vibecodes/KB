#!/bin/bash
# The only command the GitHub Actions deploy key can run on the VM.
# Installed as /usr/local/sbin/kbgha-run by setup-ssh-deploy.sh; runs as root through sudo.
#
# authorized_keys forces every login with the key into:
#   sudo /usr/local/sbin/kbgha-run "$SSH_ORIGINAL_COMMAND"
# so GitHub can send only arguments, never code. Accepted commands:
#   deploy   <staging|production> <version> <sha256> <commit>
#   rollback <staging|production> [backup folder]
#   list     <staging|production>
#   audit    <staging|production> <version|current> <pre|post>   (read-only; see remote-audit.sh)
# Releases are downloaded only from this repository's GitHub Releases, and must match
# the given SHA-256. Environment names map to services here, not in GitHub.
set -uo pipefail
REPO=manideep-vibecodes/KB
LIB=/usr/local/lib/kbgha
LOG=/var/log/kbgha.log

service_for() {   # environment -> "service port"
  case $1 in
    staging) echo "kb-staging 8001" ;;
    production) echo "kb-prod 8002" ;;
    *) return 1 ;;
  esac
}

fail() { echo "RESULT=failed"; echo "MESSAGE=$1"; exit 0; }

[[ ${1:-} =~ ^[A-Za-z0-9._\ -]{1,200}$ ]] || fail "refused: unexpected characters in the command"
read -r -a ARGS <<<"$1"
ACTION=${ARGS[0]:-}; ENV=${ARGS[1]:-}
read -r NAME PORT < <(service_for "$ENV") || fail "refused: unknown environment '$ENV'"
echo "$(date -u +%FT%TZ) by=${SUDO_USER:-unknown} $1" >>"$LOG"

exec 9>/run/kbgha.lock
flock -w 600 9 || fail "another deploy or rollback is still running"

bundle=$(mktemp)
trap 'rm -f "$bundle"' EXIT
case $ACTION in
  deploy)
    (( ${#ARGS[@]} == 5 )) || fail "usage: deploy <env> <version> <sha256> <commit>"
    VERSION=${ARGS[2]}; SHA256=${ARGS[3]}; COMMIT=${ARGS[4]}
    [[ $VERSION =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "bad version"
    URL="https://github.com/$REPO/releases/download/$VERSION/kb-$VERSION.tgz"
    cat "$LIB/remote-common.sh" "$LIB/remote-deploy.sh" >"$bundle"
    bash "$bundle" "$URL" "$SHA256" "$COMMIT" "$NAME" "$PORT" "$VERSION"
    ;;
  audit)
    (( ${#ARGS[@]} == 4 )) || fail "usage: audit <env> <version> <pre|post>"
    [[ ${ARGS[2]} =~ ^(v[0-9]+\.[0-9]+(\.[0-9]+)?|current)$ && ${ARGS[3]} =~ ^(pre|post)$ ]] || fail "bad audit arguments"
    cat "$LIB/remote-common.sh" "$LIB/remote-audit.sh" >"$bundle"
    bash "$bundle" "$NAME" "$PORT" "$ENV" "${ARGS[2]}" "${ARGS[3]}"
    ;;
  rollback|list)
    (( ${#ARGS[@]} <= 3 )) || fail "usage: $ACTION <env> [backup]"
    cat "$LIB/remote-common.sh" "$LIB/remote-rollback.sh" >"$bundle"
    bash "$bundle" "$NAME" "$PORT" "$ACTION" "${ARGS[2]:-}"
    ;;
  *) fail "refused: unknown action '$ACTION'" ;;
esac
