#!/usr/bin/env bash
# Run a deploy, rollback or list on the VM over SSH, print its output, add its checks to
# the job summary, and set the exit code. The VM side is /usr/local/sbin/kbgha-run
# (vm-entry.sh): the key can only run that, so this sends arguments, never code.
#
# Usage: run-on-vm.sh deploy <env> <version> <sha256> <commit>
#        run-on-vm.sh rollback <env> [backup]
#        run-on-vm.sh list <env>
#        run-on-vm.sh audit <env> <version> <pre|post>
# Environment: VM_HOST, VM_SSH_KEY (private key), VM_SSH_KNOWN_HOSTS (host key line),
#              VM_SSH_USER (default kbgha)
set -euo pipefail
: "${VM_HOST:?set VM_HOST}" "${VM_SSH_KEY:?set the VM_SSH_KEY secret}" "${VM_SSH_KNOWN_HOSTS:?set VM_SSH_KNOWN_HOSTS}"
action=$1

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
( umask 077; printf '%s\n' "$VM_SSH_KEY" >"$dir/key"; printf '%s\n' "$VM_SSH_KNOWN_HOSTS" >"$dir/known_hosts" )

set +e
out=$(ssh -i "$dir/key" -o IdentitiesOnly=yes -o BatchMode=yes \
          -o UserKnownHostsFile="$dir/known_hosts" -o StrictHostKeyChecking=yes \
          -o ConnectTimeout=30 -o ServerAliveInterval=30 \
          "${VM_SSH_USER:-kbgha}@$VM_HOST" "$*" 2>&1)
rc=$?
set -e
echo "$out"
[[ $rc == 0 ]] || echo "::warning::ssh exited with $rc"

result=$(sed -n 's/^RESULT=//p' <<<"$out" | tail -1)
message=$(sed -n 's/^MESSAGE=//p' <<<"$out" | tail -1)

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    echo "### On the VM: ${result:-no result}"
    echo
    echo "${message:-The VM sent no result. See the log.}"
    if grep -q '^CHECK|' <<<"$out"; then
      echo
      echo "| ID | Severity | Result | Reason |"
      echo "|---|---|---|---|"
      grep '^CHECK|' <<<"$out" | awk -F'|' '{printf "| %s | %s | %s | %s |\n", $2, $3, $4, $5}'
    fi
    if grep -q '^BACKUP|' <<<"$out"; then
      echo
      echo "| Backup | Version |"
      echo "|---|---|"
      grep '^BACKUP|' <<<"$out" | awk -F'|' '{printf "| `%s` | %s |\n", $2, $3}'
    fi
  } >>"$GITHUB_STEP_SUMMARY"
fi

case $result in
  deployed|listed|audited) exit 0 ;;
  rolled-back) [[ $action == rollback ]] && exit 0 || exit 1 ;;   # a deploy that rolled back is a failure
  needs-key) echo "::warning::$message"; exit 0 ;;
  *) echo "::error::${message:-no result from the VM}"; exit 1 ;;
esac
