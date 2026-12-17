#!/usr/bin/env bash
set -Eeuo pipefail
DEBUG_KIND=kata
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)/common/config.sh"
linux_init
export KATA_BUNDLE=$WORKDIR/guest/bundle
export KATA_CONFIG=$WORKDIR/guest/configuration.toml
python3 "$DEBUG_DIR/tools/check_kata_vm.py" "$KATA_CONFIG" >/dev/null
[[ -s "$KATA_BUNDLE/config.json" && -s "$KATA_BUNDLE/rootfs.ext4" ]] || die 'Run dev.sh guest first.'
exec 9>"$WORKDIR/vm.lock"
flock -n 9 || die 'Kata VM already running.'
# rustjail populates /dev inside the writable container disk on each boot.
# Preserve the pristine disk even when a debugging session is interrupted.
disk=$(mktemp "$KATA_BUNDLE/rootfs.XXXXXXXX")
trap 'rm -f -- "$disk"' EXIT
cp --reflink=auto --sparse=always "$KATA_BUNDLE/rootfs.ext4" "$disk"
mv -T "$disk" "$KATA_BUNDLE/run.ext4"
exec unshare --mount --uts --ipc --pid --fork --kill-child --mount-proc --propagation private \
    bash "$DEBUG_DIR/tools/isolated.sh" "$@"
