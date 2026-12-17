#!/usr/bin/env bash
set -Eeuo pipefail
mount -t tmpfs tmpfs /opt
mount -t tmpfs tmpfs /run
export KATA_CONF_FILE=/opt/kata/share/defaults/kata-containers/runtime-rs/configuration.toml
mkdir -p "$(dirname "$KATA_CONF_FILE")"
cp "$KATA_CONFIG" "$KATA_CONF_FILE"
cd "$KATA_BUNDLE"
exec "$@"
