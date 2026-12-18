#!/usr/bin/env bash
# Mirror the compiled tree for source navigation without sharing Linux build objects.
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/config.sh"
[[ "$WORKDIR" == /var/tmp/fc-debug-config ]] || {
    echo 'The Guest VS Code launch requires WORKDIR=/var/tmp/fc-debug-config.' >&2
    exit 1
}
cache=$FC_DIR/output/guest
mount=$cache/source
mkdir -p "$mount"
if [[ $(uname -s) == Darwin ]] && ! python3 -c 'import os,sys; sys.exit(not os.path.ismount(sys.argv[1]))' "$mount"; then
    image=$cache/source.sparsebundle
    if [[ ! -d "$image" ]]; then
        hdiutil create -size 8g -type SPARSEBUNDLE -fs 'Case-sensitive APFS' -volname fc-guest-source "$image"
    fi
    hdiutil attach "$image" -mountpoint "$mount" -nobrowse
fi
tree=$mount/linux-$GUEST_RELEASE
if [[ ${1:-} != --refresh && -s "$tree/init/main.c" && -s "$tree/.build-id" ]]; then
    id=$(cat "$tree/.build-id")
else
    id=none
fi
stage=$(mktemp -d "$cache/export.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
"$FC_DIR/dev.sh" guest-export "${stage##*/}" "$id"
if [[ -s "$stage/source.tar" ]]; then
    fresh=$(mktemp -d "$mount/.source.XXXXXXXX")
    trap 'rm -rf -- "$stage" "$fresh"' EXIT
    tar -xf "$stage/source.tar" -C "$fresh"
    test -s "$fresh/init/main.c"
    find "$fresh" -type f -exec chmod a-w {} +
    cp "$stage/build-id" "$fresh/.build-id"
    if [[ -d "$tree" ]]; then
        [[ -f "$tree/.build-id" ]] || { echo "Unmanaged source directory: $tree" >&2; exit 1; }
        mv "$tree" "$fresh.old"
    fi
    if ! mv "$fresh" "$tree"; then
        if [[ -d "$fresh.old" ]]; then mv "$fresh.old" "$tree"; fi
        exit 1
    fi
    if [[ -d "$fresh.old" ]]; then rm -rf -- "$fresh.old"; fi
fi
echo "Guest kernel sources: $tree"
