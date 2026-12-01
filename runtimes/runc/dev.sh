#!/usr/bin/env bash
set -Eeuo pipefail
DEBUG_KIND=runc
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/common/config.sh"

need_binary() {
    [[ -x "$BIN_DIR/runc" ]] || die 'Run dev.sh build first.'
}

build() {
    need_source
    [[ -f "$SOURCE_DIR/libcontainer/container_linux.go" ]] || die 'Expected an opencontainers/runc checkout.'
    cd "$SOURCE_DIR"
    # Keep absolute source paths: macOS and the home-mounted Linux Host see the
    # same checkout. CGO is required by libcontainer/nsenter, even without seccomp.
    local commit temporary
    commit=$(git describe --dirty --long --always)
    temporary=$(mktemp -d "$BIN_DIR/.build.XXXXXX")
    trap 'rm -rf -- "$temporary"' EXIT
    CGO_ENABLED=1 go build -mod=vendor -p "$JOBS" -gcflags='all=-N -l' \
        -tags "$RUNC_BUILD_TAGS" -ldflags "-X main.gitCommit=$commit" \
        -o "$temporary/runc" .
    git rev-parse HEAD > "$temporary/source.commit"
    # Replace the inode so an existing debug target keeps its original binary.
    mv -f "$temporary/runc" "$BIN_DIR/runc"
    mv -f "$temporary/source.commit" "$BIN_DIR/source.commit"
    rm -rf -- "$temporary"
    trap - EXIT
    "$BIN_DIR/runc" --version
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
        bundle)
            need_binary
            python3 "$DEBUG_DIR/tools/bundle.py" "$BIN_DIR/runc" "$RUNC_BUNDLE" "$@" ;;
        dap) exec python3 "$DEBUG_COMMON/dlv_server.py" "$WORKDIR" "$DEBUG_PORT" dap ;;
        run)
            need_binary
            exec "$BIN_DIR/runc" --root="$WORKDIR/state" "$@" ;;
        ps)
            need_binary
            "$BIN_DIR/runc" --root="$WORKDIR/state" list
            printf '\nHost runc processes (use a Host PID when attaching):\n'
            ps -eo pid,ppid,stat,comm,args | awk 'NR==1 || $4=="runc" || $4=="runc:[1:CHILD]" || $4=="runc:[2:INIT]"' ;;
        stop)
            need_binary
            exec "$BIN_DIR/runc" --root="$WORKDIR/state" delete --force "$RUNC_ID" ;;
        *) die 'Unknown Linux command.' ;;
    esac
    exit
fi

case ${1:-help} in
    bind) python3 "$DEBUG_COMMON/bind.py" runc "${2:?Usage: dev.sh bind /path/to/runc}" ;;
    setup|doctor|build|bundle|run|ps|stop) remote "$@" ;;
    dap)
        export MACHINE DEBUG_PORT
        if [[ $(uname -s) == Darwin ]]; then exec python3 "$DEBUG_COMMON/dap_bridge.py"; fi
        remote dap ;;
    help|-h|--help)
        cat <<'EOF'
Usage: ./dev.sh COMMAND
  bind PATH      Bind an existing opencontainers/runc checkout; generate workspace
  setup          Install Ubuntu dependencies, official Go and Delve
  doctor         Check source, tools and container prerequisites
  build          Build bin/runc with CGO, DWARF and Go optimizations disabled
  bundle [ARGS...]  Prepare an OCI BusyBox bundle; preserve an existing config
  dap            Start Linux Delve DAP and macOS forwarding (also started by F5)
  run ARGS...    Run bin/runc with this environment's isolated --root
  ps             List managed containers and Host runc PIDs
  stop           Force-delete only RUNC_ID from this environment's --root
On macOS use the shared Ubuntu Host; on Linux run as root.
EOF
        ;;
    *) die "Unknown command: $1 (see dev.sh help)." ;;
esac
