#!/usr/bin/env bash
set -euo pipefail

[ "$(uname -s)" = Linux ] || exit 0
sudo apt-get install -y bubblewrap
if sysctl -n kernel.apparmor_restrict_unprivileged_userns >/dev/null 2>&1; then
  sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
fi
bwrap --unshare-all --die-with-parent --new-session --proc /proc --dev /dev --tmpfs /tmp \
  --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 /bin/true
