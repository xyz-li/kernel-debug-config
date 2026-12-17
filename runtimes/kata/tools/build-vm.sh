#!/usr/bin/env bash
# Use the checkout's dependencies without editing its Cargo workspace.
set -Eeuo pipefail
driver=$WORKDIR/vm-driver
mkdir -p "$driver"
cp "$SOURCE_DIR/Cargo.lock" "$driver/"
cat > "$driver/Cargo.toml" <<TOML
[package]
name = "kata-vm"
version = "0.1.0"
edition = "2021"

[[bin]]
name = "kata-vm"
path = "$DEBUG_DIR/tools/kata_vm.rs"

[dependencies]
anyhow = "1"
tokio = { version = "1", features = ["rt-multi-thread"] }
slog = "2"
slog-scope = "4"
logging = { path = "$SOURCE_DIR/src/libs/logging" }
kata-types = { path = "$SOURCE_DIR/src/libs/kata-types", features = ["safe-path"] }
common = { path = "$SOURCE_DIR/src/runtime-rs/crates/runtimes/common" }
runtimes = { path = "$SOURCE_DIR/src/runtime-rs/crates/runtimes" }
TOML
sed -n '/^\[patch.crates-io\]/,/^\[.*\]/{ /^\[patch.crates-io\]/p; /^[^[]/p; }' "$SOURCE_DIR/Cargo.toml" >> "$driver/Cargo.toml"
target=$(uname -m)-unknown-linux-gnu
cargo build --offline --target "$target" --manifest-path "$driver/Cargo.toml"
cp "$CARGO_TARGET_DIR/$target/debug/kata-vm" "$BIN_DIR/kata-vm-debug"
