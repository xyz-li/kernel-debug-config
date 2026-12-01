#!/usr/bin/env bash
set -Eeuo pipefail
DEBUG_KIND=gvisor
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/common/config.sh"
BOOT_DEBUG_SOURCE=$DEBUG_DIR/output/boot-debug-source
BOOT_DEBUG_BIN=$DEBUG_DIR/output/boot-debug-bin
BOOT_DEBUG_TMP=/var/tmp/gvisor-boot-debug

boot_sentry_pid() {
    local pids=()
    mapfile -t pids < <(ps -eo pid=,args= | awk -v root="--root=$BOOT_DEBUG_TMP/" \
        '$2 == "runsc-sandbox" && index($0, root) {print $1}')
    [[ ${#pids[@]} == 1 ]] || die "Expected one boot-debug Sentry, found ${#pids[@]}; run dev.sh boot-run."
    printf '%s\n' "${pids[0]}"
}

boot_tracer_pid() {
    awk '$1 == "TracerPid:" {print $2}' "/proc/$1/status"
}

build() {
    need_source
    local install_dir=${1:-$BIN_DIR}
    [[ -f "$SOURCE_DIR/.bazelversion" ]] || die 'Expected the upstream gVisor Bazel checkout.'
    cd "$SOURCE_DIR"
    local bazel=(bazelisk --output_user_root="$WORKDIR/bazel" --host_jvm_args=-Xmx1536m)
    # Keep Go optimizations for nosplit stack limits, but preserve call frames and DWARF.
    local build_flags=(-c fastbuild --strip=never --@io_bazel_rules_go//go/config:gc_goopts=-l)
    "${bazel[@]}" build "${build_flags[@]}" --jobs="$JOBS" --symlink_prefix="$WORKDIR/links/" //:release
    local output
    output=$("${bazel[@]}" info "${build_flags[@]}" bazel-bin)
    # Current gVisor requires the adjacent gvisor-bin sidecars, including Sentry.
    [[ -d "$output/release" ]] || die 'The checkout must provide the upstream //:release layout.'
    # Bazel outputs are read-only; replace installed files instead of writing through them.
    mkdir -p "$install_dir"
    cp -aL --remove-destination "$output/release/." "$install_dir/"
    git rev-parse HEAD > "$install_dir/source.commit"
    file "$install_dir/runsc"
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
        build) build "$@" ;;
        boot-build)
            SOURCE_DIR=$BOOT_DEBUG_SOURCE
            build "$BOOT_DEBUG_BIN" ;;
        boot-run)
            [[ -x "$BOOT_DEBUG_BIN/runsc" ]] || die 'Run dev.sh boot-build first.'
            existing=$(ps -eo pid=,args= | awk -v root="--root=$BOOT_DEBUG_TMP/" \
                '$2 == "runsc-sandbox" && index($0, root) {print $1}')
            [[ -z "$existing" ]] || die "Boot-debug Sentry is already running (PID $existing); stop it before boot-run."
            mkdir -p "$BOOT_DEBUG_TMP"
            chmod 1777 "$BOOT_DEBUG_TMP"
            rm -f "$BOOT_DEBUG_TMP/resume"
            printf 'Boot-debug sandbox starting; attach to its Sentry PID, then run dev.sh boot-resume.\n'
            exec env TMPDIR="$BOOT_DEBUG_TMP" "$BOOT_DEBUG_BIN/runsc" \
                --root="$BOOT_DEBUG_TMP/state" --platform=systrap --network=none \
                do /bin/sleep 300 ;;
        boot-status)
            pid=$(boot_sentry_pid)
            tracer=$(boot_tracer_pid "$pid")
            printf 'Sentry PID: %s\nTracerPid: %s\n' "$pid" "$tracer"
            if [[ -e "$BOOT_DEBUG_TMP/resume" ]]; then
                printf 'Boot pause: released\n'
            else
                printf 'Boot pause: waiting\n'
            fi ;;
        boot-resume)
            [[ -d "$BOOT_DEBUG_TMP" ]] || die 'Run dev.sh boot-run first.'
            [[ ! -e "$BOOT_DEBUG_TMP/resume" ]] || die 'Boot pause was already released; restart dev.sh boot-run.'
            pid=$(boot_sentry_pid)
            tracer=$(boot_tracer_pid "$pid")
            [[ "$tracer" =~ ^[1-9][0-9]*$ ]] || die "Sentry PID $pid is not attached to Delve (TracerPid=$tracer); check VSCode Debug Console, then retry."
            touch "$BOOT_DEBUG_TMP/resume"
            printf 'Released boot pause for Sentry PID %s.\n' "$pid" ;;
        dap)
            exec python3 "$DEBUG_COMMON/dlv_server.py" "$WORKDIR" "$DEBUG_PORT" "$command" "$@" ;;
        run)
            [[ -x "$BIN_DIR/runsc" ]] || die 'Run dev.sh build first.'
            exec "$BIN_DIR/runsc" --root="$WORKDIR/state" --platform=systrap "$@" ;;
        ps)
            # Match sandbox/gofer command lines, excluding platform helpers and this filter.
            ps -eo pid,ppid,stat,comm,args | awk 'NR==1 || $5=="runsc-sandbox" || $5=="runsc-gofer" || ($4=="runsc" && / (boot|gofer)( |$)/)'
            ;;
        *) die 'Unknown Linux command.' ;;
    esac
    exit
fi

case ${1:-help} in
    bind) python3 "$DEBUG_COMMON/bind.py" gv "${2:?Usage: dev.sh bind /path/to/gvisor}" ;;
    boot-prepare) python3 "$DEBUG_DIR/tools/prepare_boot_debug.py" "$SOURCE_DIR" "$BOOT_DEBUG_SOURCE" ;;
    setup|doctor|build|run|ps|boot-build|boot-run|boot-status|boot-resume) remote "$@" ;;
    dap)
        export MACHINE DEBUG_PORT
        if [[ $(uname -s) == Darwin ]]; then exec python3 "$DEBUG_COMMON/dap_bridge.py"; fi
        remote dap ;;
    *) cat <<'EOF'
Usage: ./dev.sh COMMAND
  bind PATH      Bind an existing google/gvisor checkout; generate local workspace
  setup          Install Ubuntu dependencies, official Go, Delve and Bazelisk
  doctor         Check source and tools
  build          Bazel debug build of //:release, including gvisor-bin sidecars
  dap            Start Linux Delve DAP and macOS loopback forwarding (also started by F5)
  run ARGS...    Run the built runsc with an isolated state directory
  ps             Show Linux Sentry/Gofer PIDs for attaching
  boot-prepare   Clone bound gVisor source with an opt-in Sentry boot pause
  boot-build     Build the isolated boot-debug release
  boot-run       Start a sandbox paused at Sentry Boot.Execute
  boot-status    Show the boot-debug Sentry PID, debugger attachment, and pause state
  boot-resume    Release the Sentry boot pause after attaching Delve
EOF
    ;;
esac
