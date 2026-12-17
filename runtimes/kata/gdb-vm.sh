#!/usr/bin/env bash
set -Eeuo pipefail
exec bash "$(dirname -- "$0")/tools/run-vm.sh" /usr/bin/gdb "$@"
