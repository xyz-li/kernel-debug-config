# Run with ./dev.sh guest-gdb -batch -x "$PWD/tests/smoke_guest.gdb"
# after ./dev.sh guest-debug starts waiting. Use ./dev.sh stop if still running.
set pagination off
set confirm off
python
import gdb

def stop_at(function, hardware=True):
    kind = gdb.BP_HARDWARE_BREAKPOINT if hardware else gdb.BP_BREAKPOINT
    breakpoint = gdb.Breakpoint(function, type=kind, temporary=True)
    gdb.execute("continue")
    frame = gdb.newest_frame()
    location = frame.find_sal()
    if frame.name() != function or not location.symtab or not location.symtab.filename.endswith("init/main.c"):
        raise gdb.GdbError("Unexpected stop while waiting for " + function)
    print("Hit {} in {}:{}".format(function, location.symtab.filename, location.line))

stop_at("start_kernel")
banner = gdb.parse_and_eval("(const char *)linux_banner").string()
print(banner)
if not banner.startswith("Linux version 6.18.68 ") or int(gdb.parse_and_eval("init_task.pid")) != 0:
    raise gdb.GdbError("Unexpected kernel banner or init_task.pid")
before = gdb.newest_frame().pc()
gdb.execute("stepi")
if gdb.newest_frame().pc() == before:
    raise gdb.GdbError("Guest did not single-step")
stop_at("do_one_initcall", hardware=False)
gdb.execute("bt 3")
stop_at("run_init_process")
gdb.execute("bt 3")
if gdb.parse_and_eval("init_filename").string() != "/sbin/init":
    raise gdb.GdbError("Unexpected init executable")
end
detach
