#!/usr/bin/env bash
# VSCode MI pipe: no TTY, no banners or stdout logging before GDB starts.
set -Eeuo pipefail
mode=
case ${1:-} in
    --guest-kernel) mode=guest-mi; shift ;;
    --joint-guest) mode=joint-guest; shift ;;
    --joint-vmm) mode=joint-vmm; shift ;;
esac
if [[ ${1:-} == --guest-mode ]]; then
    export FC_GUEST_MODE=${2:?Missing Guest mode}
    shift 2
fi
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/config.sh"
source "$FC_DIR/../common/mi-pipe.sh"
prepare_mi_pipe "$@"
if [[ -n "$mode" && ${1:-} == /usr/bin/gdb ]]; then
    [[ $# == 2 && $2 == --interpreter=mi* ]] || exit 1
    set -- /bin/bash "$FC_DIR/run-firecracker.sh" "$mode" "$2"
elif [[ "$mode" == guest-mi || "$mode" == joint-guest ]]; then
    # Remote target PIDs are virtual. Let MIEngine fall back to -exec-interrupt
    # instead of forwarding its auxiliary kill command to the Ubuntu host.
    exit 1
fi
case "$GUEST_MODE" in liquidmetal|serial|ssh) ;; *) echo 'Invalid Guest mode' >&2; exit 2 ;; esac
opts=(--env "FC_GUEST_MODE=$GUEST_MODE")
for key in WORKDIR EXISTING_LAB FC_SOURCE FC_BIN KERNEL BASE_ROOTFS AGENT_BIN VSOCK_CONNECT \
    TAP_DEV HOST_IP GUEST_IP PREFIX GUEST_MAC DNS_SERVER DNS_SECONDARY ENABLE_NETWORK \
    ENABLE_NAT UPLINK_IF AGENT_PORT VCPUS MEMORY_MIB ROOTFS_SIZE GUEST_DEBUG VMLINUX LOG_LEVEL \
    SSH_PORT SSH_IDENTITY; do
    opts+=(--env "$key=${!key}")
done
exec /usr/local/bin/container machine run -n "$MACHINE" --root "${MI_PIPE_FLAGS[@]}" "${opts[@]}" -- "$@"
