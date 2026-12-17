#!/usr/bin/env bash
# Invoked under the Firecracker run lock on the Linux ARM64 Host.
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/config.sh"
archive=linux-$GUEST_RELEASE.tar.xz
digest=9d7f704852de64d324b3583de3c639762895dfb4a00ef788a7109ac6591e340b
config="$FC_SOURCE/resources/guest_configs/microvm-kernel-ci-aarch64-${GUEST_RELEASE%.*}.config"
[[ -s "$config" ]] || { echo "Missing Firecracker kernel config: $config" >&2; exit 1; }
if [[ ! -d "$GUEST_TREE" ]]; then
    tmp=$(mktemp -d "$WORKDIR/.guest-build.XXXXXX")
    trap 'rm -rf -- "$tmp"' EXIT
    if [[ -s "$FC_DIR/output/guest/$archive" ]]; then
        cp "$FC_DIR/output/guest/$archive" "$tmp/$archive"
    else
        curl -fLSs --retry 3 "https://cdn.kernel.org/pub/linux/kernel/v6.x/$archive" -o "$tmp/$archive"
    fi
    (cd "$tmp"; echo "$digest  $archive" | sha256sum -c -)
    tar --no-same-owner -xJf "$tmp/$archive" -C "$tmp"
    mv "$tmp/linux-$GUEST_RELEASE" "$GUEST_TREE"
fi

cd "$GUEST_TREE"
export ARCH=arm64
rm -f .fc-ready
cp "$config" .config
scripts/config --disable DEBUG_INFO_NONE --enable DEBUG_INFO_DWARF4 \
    --disable DEBUG_INFO_REDUCED --disable DEBUG_INFO_BTF --disable RANDOMIZE_BASE \
    --disable SCHED_MC --disable SCHED_MC_PRIO
make olddefconfig
for option in ARM64_4K_PAGES FRAME_POINTER DEBUG_INFO DEBUG_INFO_DWARF4 VIRTIO_MMIO VIRTIO_BLK \
              VIRTIO_NET VIRTIO_VSOCKETS EXT4_FS SERIAL_8250_CONSOLE SERIAL_OF_PLATFORM; do
    grep -qx "CONFIG_$option=y" .config || { echo "Missing CONFIG_$option=y" >&2; exit 1; }
done
make -j"${JOBS:-$(nproc)}" Image
release=$(cat include/config/kernel.release)
[[ "$release" == "$GUEST_RELEASE" ]] || { echo "Unexpected Guest kernel release: $release" >&2; exit 1; }
file arch/arm64/boot/Image vmlinux
# Kata also uses the historical path. Keep existing images available for rollback.
if [[ ! -e "$WORKDIR/guest-Image" && ! -L "$WORKDIR/guest-Image" ]]; then
    ln -s "$GUEST_IMAGE" "$WORKDIR/guest-Image"
fi
touch .fc-ready
