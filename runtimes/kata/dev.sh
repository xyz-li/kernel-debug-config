#!/usr/bin/env bash
set -Eeuo pipefail
DEBUG_KIND=kata
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/common/config.sh"

build() {
    need_source
    setup_rust
    local channel target
    channel=${KATA_RUST_VERSION:-$(python3 - "$SOURCE_DIR/rust-toolchain.toml" <<'PY'
import sys, tomllib
with open(sys.argv[1], 'rb') as f:
    print(tomllib.load(f)['toolchain']['channel'])
PY
)}
    target=$(uname -m)-unknown-linux-gnu
    export RUSTUP_TOOLCHAIN=$channel
    if ! rustup run "$channel" rustc --version >/dev/null 2>&1; then
        rustup toolchain install "$channel" --profile minimal
    fi
    export CARGO_TARGET_DIR=$WORKDIR/target
    export CARGO_PROFILE_DEV_DEBUG=2 CARGO_PROFILE_DEV_OPT_LEVEL=0 CARGO_PROFILE_DEV_STRIP=none
    export CARGO_BUILD_JOBS=$JOBS
    export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$SOURCE_DIR=/src/kata-containers"$'\x1f''-Cforce-frame-pointers=yes'
    cd "$SOURCE_DIR"
    local selection=${1:-all}
    if [[ "$selection" == all || "$selection" == runtime ]]; then
        # Cargo alone does not render the upstream Rust source templates.
        make -C src/runtime-rs crates/shim/src/config.rs
        rustup run "$channel" cargo build --locked --target "$target" \
            --manifest-path src/runtime-rs/Cargo.toml --bin containerd-shim-kata-v2 --bin shim-ctl
        cp "$WORKDIR/target/$target/debug/containerd-shim-kata-v2" "$BIN_DIR/containerd-shim-kata-v2-debug"
        cp "$WORKDIR/target/$target/debug/shim-ctl" "$BIN_DIR/shim-ctl-debug"
    fi
    if [[ "$selection" == all || "$selection" == agent ]]; then
        make -C src/agent src/version.rs
        rustup run "$channel" cargo build --locked --target "$target" --manifest-path src/agent/Cargo.toml
        rustup run "$channel" cargo build --locked --target "$target" --manifest-path src/tools/agent-ctl/Cargo.toml
        cp "$WORKDIR/target/$target/debug/kata-agent" "$BIN_DIR/kata-agent-debug"
        cp "$WORKDIR/target/$target/debug/kata-agent-ctl" "$BIN_DIR/kata-agent-ctl"
    fi
    [[ "$selection" == all || "$selection" == runtime || "$selection" == agent ]] || die 'build accepts all, runtime or agent.'
    if [[ "$selection" == all ]]; then
        bash "$DEBUG_DIR/tools/build-vm.sh"
    fi
    git rev-parse HEAD > "$BIN_DIR/source.commit"
}

if [[ ${1:-} == _linux ]]; then
    shift
    decode_args "$@"
    set -- "${DECODED_ARGS[@]}"
    linux_init
    command=${1:-help}; shift || true
    case "$command" in
        setup)
            exec 9> "$TOOLS_DIR/setup.lock"
            flock 9
            setup_packages; setup_rust ;;
        doctor) doctor ;;
        build) build "$@" ;;
        bundle) python3 "$DEBUG_DIR/tools/bundle.py" "$KATA_BUNDLE" ;;
        guest)
            need_source
            setup_rust
            export RUSTUP_TOOLCHAIN=${KATA_RUST_VERSION:-$(cd "$SOURCE_DIR" && rustup show active-toolchain | cut -d' ' -f1)}
            export KATA_FC_BIN=${KATA_FC_BIN:-$DEBUG_ROOT/fc/bin/firecracker-debug}
            export KATA_KERNEL=${KATA_KERNEL:-/var/tmp/fc-debug-config/guest-Image}
            bash "$DEBUG_DIR/tools/guest.sh" ;;
        vm-check)
            if [[ ${1:-} == guest || -z "$KATA_CONFIG" ]]; then
                KATA_CONFIG=$WORKDIR/guest/configuration.toml
                [[ -s "$WORKDIR/guest/bundle/rootfs.ext4" ]] || die 'Run dev.sh guest first.'
            fi
            [[ -f "$KATA_CONFIG" ]] || die 'Run dev.sh guest or supply a rendered KATA_CONFIG.'
            python3 "$DEBUG_DIR/tools/check_kata_vm.py" "$KATA_CONFIG" ;;
        agent-check)
            [[ -f "$KATA_BUNDLE/config.json" ]] || die 'Run dev.sh bundle first.'
            exec "$BIN_DIR/kata-agent-ctl" connect --server-address "$KATA_AGENT_SERVER_ADDR" \
                --bundle-dir "$KATA_BUNDLE" -c Check GetGuestDetails ;;
        vm)
            if [[ -z "$KATA_CONFIG" ]]; then
                exec bash "$DEBUG_DIR/tools/run-vm.sh" "$BIN_DIR/kata-vm-debug" "$@"
            fi
            python3 "$DEBUG_DIR/tools/check_kata_vm.py" "$KATA_CONFIG"
            [[ -f "$KATA_BUNDLE/config.json" ]] || die 'Run dev.sh bundle first.'
            export KATA_CONF_FILE=$KATA_CONFIG
            cd "$KATA_BUNDLE"
            exec "$BIN_DIR/shim-ctl-debug" "$@" ;;
        *) die 'Unknown Linux command.' ;;
    esac
    exit
fi
case ${1:-help} in
    bind) python3 "$DEBUG_COMMON/bind.py" kata "${2:?Usage: dev.sh bind /path/to/kata-containers}" ;;
    setup|doctor|build|bundle|guest|agent-check|vm-check|vm) remote "$@" ;;
    *) cat <<'EOF'
Usage: ./dev.sh COMMAND
  bind PATH          Bind a kata-containers checkout and generate local workspace
  setup              Install Ubuntu build dependencies and Rustup
  doctor             Check source and tools
  build [all|runtime|agent]  Build unoptimized GNU debug binaries from your checkout
  bundle             Create a minimal local OCI bundle using Ubuntu busybox-static
  agent-check        Call Check / GetGuestDetails on the standalone debug Agent
  guest              Build the Kata Agent and BusyBox disks and render Firecracker config after build all
  vm-check           Validate real VM assets, KVM and selected vsock backend
  vm                 Run the Guest lifecycle (upstream shim-ctl for custom KATA_CONFIG)
VSCode supports entry debugging of the Rust shim, shim-ctl and Agent.
EOF
    ;;
esac
