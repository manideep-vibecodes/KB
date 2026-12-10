#!/usr/bin/env bash
# Run remote-common.sh + one remote script on the VM through Azure run-command,
# print its output, add its checks to the job summary, and set the exit code.
# Needs an `az login` session and VM_RESOURCE_GROUP / VM_NAME in the environment.
#
# Usage: run-on-vm.sh <remote script> [arguments...]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
script=$1; shift
: "${VM_RESOURCE_GROUP:?set VM_RESOURCE_GROUP}" "${VM_NAME:?set VM_NAME}"

bundle=$(mktemp)
cat "$here/remote-common.sh" "$here/$script" >"$bundle"

# run-command returns the script's stdout and stderr in one message (last 4 KB of each).
out=$(az vm run-command invoke -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" \
        --command-id RunShellScript --scripts @"$bundle" --parameters "$@" \
        --query 'value[0].message' -o tsv)
rm -f "$bundle"
echo "$out"

result=$(sed -n 's/^RESULT=//p' <<<"$out" | tail -1)
message=$(sed -n 's/^MESSAGE=//p' <<<"$out" | tail -1)

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    echo "### On the VM: ${result:-no result}"
    echo
    echo "${message:-The script ended without a result. See the log.}"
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
  deployed|listed) exit 0 ;;
  rolled-back) [[ $script == remote-rollback.sh ]] && exit 0 || exit 1 ;;   # a deploy that rolled back is a failure
  needs-key) echo "::warning::$message"; exit 0 ;;
  *) echo "::error::${message:-no result from the VM}"; exit 1 ;;
esac
