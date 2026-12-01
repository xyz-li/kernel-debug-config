#!/usr/bin/env python3
"""Create an isolated gVisor checkout with an opt-in Sentry boot pause."""

from pathlib import Path
import subprocess
import sys


source = Path(sys.argv[1]).resolve(strict=True)
target = Path(sys.argv[2])
head = subprocess.check_output(
    ["git", "-C", str(source), "rev-parse", "HEAD"], text=True
).strip()
stamp = target / ".boot-debug-source"
if target.exists():
    if stamp.is_file() and stamp.read_text().strip() == head:
        print(f"Boot debug checkout ready: {target}")
        raise SystemExit(0)
    raise SystemExit(f"{target} already exists for another source revision; move it aside first")

target.parent.mkdir(parents=True, exist_ok=True)
subprocess.run(
    ["git", "clone", "--shared", "--no-hardlinks", "--quiet", str(source), str(target)],
    check=True,
)
boot = target / "runsc/cmd/sentry/sentrycmd/boot.go"
original = boot.read_text()
needle = "func (b *Boot) Execute(_ context.Context, f *flag.FlagSet, args ...any) subcommands.ExitStatus {"
if original.count(needle) != 1:
    raise SystemExit("Could not find Boot.Execute in the cloned source")
boot.write_text(
    original.replace(needle, needle + " bootDebugWait()")
    + """
// bootDebugWait pauses only the isolated boot-debug run before setup begins.
func bootDebugWait() {
    if os.Getenv("TMPDIR") != "/var/tmp/gvisor-boot-debug" {
        return
    }
    for {
        if _, err := os.Stat("/var/tmp/gvisor-boot-debug/resume"); err == nil {
            return
        }
        time.Sleep(100 * time.Millisecond)
    }
}
"""
)
stamp.write_text(head + "\n")
print(f"Created boot debug checkout: {target}")
print("Boot.Execute keeps its original line numbers in the editor.")
