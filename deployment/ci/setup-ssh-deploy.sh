#!/bin/bash
# One-time setup (and later updates) of SSH deploys from GitHub Actions. Run on the VM as root:
#
#   sudo bash setup-ssh-deploy.sh <folder with the deployment/ci scripts> "<public key line>"
#
# Creates the user kbgha, whose key can only run /usr/local/sbin/kbgha-run (vm-entry.sh),
# and installs the deploy and rollback scripts it calls. Re-run it to update the scripts
# or to rotate the key (the new public key replaces the old one).
# It touches nothing else: no other users, services or sudo rules.
set -euo pipefail
SRC=${1:?folder with vm-entry.sh and the remote-*.sh scripts}
PUBKEY=${2:?public key line, e.g. "ssh-ed25519 AAAA... github-actions"}
USER_NAME=kbgha
HOME_DIR=/var/lib/kbgha
LIB=/usr/local/lib/kbgha

[[ $PUBKEY =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]+)?$ ]] || { echo "expected one ssh-ed25519 public key line"; exit 1; }
for f in vm-entry.sh remote-common.sh remote-deploy.sh remote-rollback.sh remote-audit.sh; do
  [[ -f $SRC/$f ]] || { echo "missing $SRC/$f"; exit 1; }
done

id "$USER_NAME" &>/dev/null || useradd --system --home-dir "$HOME_DIR" --create-home --shell /bin/sh "$USER_NAME"
passwd -l "$USER_NAME" >/dev/null

install -d -m 755 -o root -g root "$LIB"
for f in remote-common.sh remote-deploy.sh remote-rollback.sh remote-audit.sh; do
  install -m 644 -o root -g root "$SRC/$f" "$LIB/$f"
done
install -m 755 -o root -g root "$SRC/vm-entry.sh" /usr/local/sbin/kbgha-run
[[ -f /var/log/kbgha.log ]] || install -m 640 -o root -g root /dev/null /var/log/kbgha.log

# sudo: this one script, nothing else. Checked with visudo before it goes live.
tmp=$(mktemp)
echo "$USER_NAME ALL=(root) NOPASSWD: /usr/local/sbin/kbgha-run" >"$tmp"
visudo -cf "$tmp" >/dev/null
install -m 440 -o root -g root "$tmp" /etc/sudoers.d/kbgha
rm -f "$tmp"

# The key can only run the entry script: no shell, terminal or forwarding ("restrict").
install -d -m 700 -o "$USER_NAME" -g "$USER_NAME" "$HOME_DIR/.ssh"
printf 'restrict,command="sudo /usr/local/sbin/kbgha-run \\"$SSH_ORIGINAL_COMMAND\\"" %s\n' "$PUBKEY" >"$HOME_DIR/.ssh/authorized_keys"
chown "$USER_NAME:$USER_NAME" "$HOME_DIR/.ssh/authorized_keys"; chmod 600 "$HOME_DIR/.ssh/authorized_keys"

echo "kbgha is set up. GitHub's known_hosts line for this VM:"
echo "<VM address> $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"
