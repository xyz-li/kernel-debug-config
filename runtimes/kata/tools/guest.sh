#!/usr/bin/env bash
set -Eeuo pipefail
guest=$WORKDIR/guest
exec 9>"$WORKDIR/vm.lock"
flock -n 9 || { echo 'Kata VM already running.' >&2; exit 1; }
mkdir -p "$guest"
export KATA_BUNDLE=$guest/bundle
stage=$(mktemp -d "$guest/root.XXXXXXXX")
trap 'rm -rf -- "$stage"; if [[ -n ${disk:-} ]]; then rm -f -- "$disk"; fi' EXIT
mkdir -p "$stage"/{dev,proc,sys,run,etc,sbin,usr/bin,var,bin}
ln -s /run "$stage/var/run"
ln -s /run "$stage/tmp"
strip -o "$stage/sbin/init" "$BIN_DIR/kata-agent-debug"
ln -s /sbin/init "$stage/usr/bin/kata-agent"
ldd "$stage/sbin/init" | awk '/=> \// {print $3} /^[[:space:]]*\// {print $1}' |
while read -r lib; do cp -L --parents "$lib" "$stage"; done
cp /bin/busybox "$stage/bin/"
ln -s busybox "$stage/bin/sh"
echo kata-guest > "$stage/etc/hostname"
# Build new regular files. Never run mkfs on an existing disk or symlink.
disk=$(mktemp "$guest/agent.XXXXXXXX")
mkfs.ext4 -q -F -d "$stage" "$disk" 128M
mv -T "$disk" "$guest/agent.ext4"
python3 "$DEBUG_DIR/tools/bundle.py" "$KATA_BUNDLE" --guest
disk=$(mktemp "$guest/container.XXXXXXXX")
mkfs.ext4 -q -F -d "$KATA_BUNDLE/rootfs" "$disk" 32M
mv -T "$disk" "$KATA_BUNDLE/rootfs.ext4"
make -C "$SOURCE_DIR/src/runtime-rs" config/configuration-rs-fc.toml
python3 - "$SOURCE_DIR/src/runtime-rs/config/configuration-rs-fc.toml" "$guest" <<'PY'
from pathlib import Path
import os, json, sys, re, tomllib
guest = Path(sys.argv[2])
config = Path(sys.argv[1]).read_text()
fc = os.environ['KATA_FC_BIN']
kernel = os.environ['KATA_KERNEL']
settings = dict(path=fc, valid_hypervisor_paths=[fc], kernel=kernel,
                image=str(guest / 'agent.ext4'), rootfs_type='ext4',
                jailer_path='', valid_jailer_paths=[], default_memory=512,
                kernel_params='console=ttyS0 root=/dev/vda init=/sbin/init systemd.unified_cgroup_hierarchy=1 quiet',
                dial_timeout_ms=100)
for key, value in settings.items():
    config, count = re.subn(rf'^{key}\s*=.*$', lambda _: f'{key} = {json.dumps(value)}', config, flags=re.M)
    if count != 1:
        raise SystemExit(f'Unexpected upstream template key {key}')
tomllib.loads(config)
(guest / 'configuration.toml').write_text(config)
PY
