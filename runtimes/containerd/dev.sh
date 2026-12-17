#!/usr/bin/env bash
set -Eeuo pipefail
DEBUG_KIND=containerd
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/common/config.sh"
export PATH="$BIN_DIR:$PATH"

need_binaries() {
    local name
    for name in containerd ctr containerd-shim-runc-v2; do
        [[ -x "$BIN_DIR/$name" ]] || die 'Run dev.sh build first.'
    done
}

need_rootfs() {
    [[ -x "$WORKDIR/rootfs/bin/busybox" ]] || die 'Run dev.sh prepare first.'
}

build() {
    need_source
    [[ -f "$SOURCE_DIR/cmd/containerd/main.go" ]] || die 'Expected a containerd checkout.'
    cd "$SOURCE_DIR"
    local module version revision temporary name tags
    module=$(awk '$1 == "module" {print $2; exit}' go.mod)
    version=$(git describe --tags --always --dirty=.m)
    revision=$(git rev-parse HEAD)
    temporary=$(mktemp -d "$BIN_DIR/.build.XXXXXX")
    trap 'rm -rf -- "$temporary"' EXIT
    # The upstream shim Makefile target does not apply DEBUG_GO_GCFLAGS. Build
    # all three commands explicitly so shim Attach has the same debug symbols.
    for name in containerd ctr containerd-shim-runc-v2; do
        tags=$CONTAINERD_BUILD_TAGS
        [[ "$name" != containerd-shim-runc-v2 ]] || tags="$tags no_grpc"
        CGO_ENABLED=0 go build -mod=vendor -p "$JOBS" -gcflags='all=-N -l' -tags "$tags" \
            -ldflags "-X $module/version.Version=$version -X $module/version.Revision=$revision -X $module/version.Package=$module" \
            -o "$temporary/$name" "./cmd/$name"
    done
    printf '%s\n' "$revision" > "$temporary/source.commit"
    for name in containerd ctr containerd-shim-runc-v2 source.commit; do
        mv -f "$temporary/$name" "$BIN_DIR/$name"
    done
    rm -rf -- "$temporary"
    trap - EXIT
    "$BIN_DIR/containerd" --version
}

ctr() {
    "$BIN_DIR/ctr" --address "$WORKDIR/containerd.sock" --namespace "$CONTAINERD_NAMESPACE" "$@"
}

environment() {
    python3 "$DEBUG_DIR/tools/environment.py" "$1" "$BIN_DIR/containerd" "$WORKDIR"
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
            setup_packages; setup_go ;;
        doctor) doctor ;;
        build) build ;;
        prepare)
            need_binaries
            environment prepare ;;
        dap) exec python3 "$DEBUG_COMMON/dlv_server.py" "$WORKDIR" "$DEBUG_PORT" dap ;;
        run)
            need_binaries
            environment prepare
            exec "$BIN_DIR/containerd" --config="$WORKDIR/config.toml" "$@" ;;
        ctr)
            need_binaries
            ctr "$@" ;;
        create)
            need_binaries
            need_rootfs
            if (( $# == 0 )); then set -- /bin/sleep 300; fi
            ctr containers create --rootfs --runtime io.containerd.runc.v2 --runc-binary "$CONTAINERD_RUNC_BINARY" \
                "$WORKDIR/rootfs" "$CONTAINERD_ID" "$@" ;;
        example)
            need_binaries
            need_rootfs
            if (( $# == 0 )); then set -- /bin/sh -c 'echo containerd-ready; exec sleep 300'; fi
            ctr run --rm --rootfs --runtime io.containerd.runc.v2 --runc-binary "$CONTAINERD_RUNC_BINARY" \
                "$WORKDIR/rootfs" "$CONTAINERD_ID" "$@" ;;
        cleanup)
            need_binaries
            # Both commands are scoped to this socket, namespace and example ID.
            names=$(ctr tasks list --quiet)
            if [[ $'\n'"$names"$'\n' == *$'\n'"$CONTAINERD_ID"$'\n'* ]]; then
                ctr tasks delete --force "$CONTAINERD_ID"
            fi
            names=$(ctr containers list --quiet)
            if [[ $'\n'"$names"$'\n' == *$'\n'"$CONTAINERD_ID"$'\n'* ]]; then
                ctr containers delete "$CONTAINERD_ID"
            fi ;;
        ps)
            need_binaries
            environment ps
            ctr --timeout 3s tasks list ;;
        stop) environment stop ;;
        *) die 'Unknown Linux command.' ;;
    esac
    exit
fi

case ${1:-help} in
    bind) python3 "$DEBUG_COMMON/bind.py" containerd "${2:?Usage: dev.sh bind /path/to/containerd}" ;;
    setup|doctor|build|prepare|run|ctr|create|example|cleanup|ps|stop) remote "$@" ;;
    dap)
        export MACHINE DEBUG_PORT
        if [[ $(uname -s) == Darwin ]]; then exec python3 "$DEBUG_COMMON/dap_bridge.py"; fi
        remote dap ;;
    help|-h|--help)
        cat <<'EOF'
Usage: ./dev.sh COMMAND
  bind PATH      Bind a containerd checkout and generate a VSCode workspace
  setup          Install Ubuntu dependencies, official Go and Delve
  doctor         Check source, tools, runc and cgroups
  build          Build daemon, ctr and runc-v2 shim with Go debug symbols
  prepare        Create isolated daemon config and a static BusyBox rootfs
  run [ARGS...]  Run this environment's containerd in the foreground
  dap            Start Linux Delve DAP and macOS forwarding (also started by F5)
  ctr ARGS...    Use this daemon's socket and dedicated namespace
  create [CMD...]  Create example container metadata; start it with ctr tasks start
  example [CMD...]  Run a real rootfs container without pulling an image
  cleanup        Force-delete the example task and container in this namespace
  ps             List this daemon, its shims and tasks (Linux PIDs)
  stop           SIGTERM only the daemon using this environment's config
On macOS use the shared Ubuntu Host; on Linux run as root.
EOF
        ;;
    *) die "Unknown command: $1 (see dev.sh help)." ;;
esac
