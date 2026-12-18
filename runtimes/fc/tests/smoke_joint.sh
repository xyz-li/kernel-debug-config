#!/usr/bin/env bash
# Run only against trusted local sources. Use an isolated VS Code profile.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
export FC_JOINT_TEST=${1:-disk}
case "$FC_JOINT_TEST" in
    disk|net) ;;
    vsock)
        source ./config.sh
        export FC_JOINT_AGENT_PORT="$AGENT_PORT" ;;
    *) echo 'Usage: ./tests/smoke_joint.sh [disk|net|vsock]' >&2; exit 2 ;;
esac
code_bin=${VSCODE_BIN:-/Applications/Visual Studio Code.app/Contents/MacOS/Code}
extensions=("$HOME"/.vscode/extensions/ms-vscode.cpptools-[0-9]*)
cpp=${CPPTOOLS_DIR:-${extensions[0]}}
[[ -x "$code_bin" && -f "$cpp/package.json" && -f output/debug.local.code-workspace ]] || {
    echo 'Install VS Code and Microsoft C/C++, then run ./dev.sh bind first.' >&2
    exit 1
}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fc-joint.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/profile/User" "$tmp/extensions"
ln -s "$cpp" "$tmp/extensions/"
cat > "$tmp/profile/User/settings.json" <<'JSON'
{
  "extensions.autoUpdate": "off",
  "extensions.autoCheckUpdates": false,
  "update.mode": "none",
  "C_Cpp.intelliSenseEngine": "disabled",
  "terminal.integrated.shellIntegration.enabled": false,
  "task.allowAutomaticTasks": "off"
}
JSON
export FC_JOINT_LOG="$tmp/events.log"
touch "$FC_JOINT_LOG"
status=0
"$code_bin" --new-window --user-data-dir="$tmp/profile" --extensions-dir="$tmp/extensions" \
    --extensionDevelopmentPath="$PWD/tests/joint" --extensionTestsPath="$PWD/tests/joint/probe.js" \
    --disable-workspace-trust --skip-welcome --skip-release-notes --disable-telemetry \
    "$PWD/output/debug.local.code-workspace" > "$tmp/code.log" 2>&1 || status=$?
cat "$FC_JOINT_LOG"
if [[ $status != 0 ]] || ! grep -qx PASS "$FC_JOINT_LOG"; then
    tail -20 "$tmp/code.log" >&2
    exit 1
fi
