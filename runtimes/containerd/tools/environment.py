#!/usr/bin/env python3
"""Prepare isolated containerd paths and identify only this environment's processes."""
import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
import tomllib


def flag_value(arguments, name):
    for index, argument in enumerate(arguments):
        if argument.startswith(name + '='):
            return argument[len(name) + 1:]
        if argument == name and index + 1 < len(arguments):
            return arguments[index + 1]
    return None


def processes(binary, workdir, proc=Path('/proc')):
    result = []
    for entry in proc.iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            arguments = (entry / 'cmdline').read_bytes().decode().rstrip('\0').split('\0')
            if not arguments:
                continue
            if arguments[0] == str(binary) and flag_value(arguments, '--config') == str(workdir / 'config.toml'):
                result.append((int(entry.name), 'daemon'))
            elif arguments[0] == str(binary.parent / 'containerd-shim-runc-v2') and (
                flag_value(arguments, '-address') or flag_value(arguments, '--address')
            ) == str(workdir / 'containerd.sock'):
                result.append((int(entry.name), 'shim'))
        except (OSError, UnicodeError):
            continue
    return sorted(result)


def configuration(version, workdir):
    if version not in (2, 3, 4):
        raise ValueError(f'Unsupported containerd config version: {version}')
    quote = lambda value: json.dumps(str(value), ensure_ascii=False)
    lines = [f'version = {version}', f'root = {quote(workdir / "root")}',
             f'state = {quote(workdir / "state")}',
             'disabled_plugins = ["io.containerd.grpc.v1.cri", "io.containerd.cri.v1.images", '
             '"io.containerd.cri.v1.runtime", "io.containerd.nri.v1.nri", '
             '"io.containerd.podsandbox.controller.v1.podsandbox", '
             '"io.containerd.server.v1.grpc-tcp"]',
             '', '[debug]', f'address = {quote(workdir / "debug.sock")}', 'level = "debug"']
    grpc = '[plugins."io.containerd.server.v1.grpc"]' if version >= 4 else '[grpc]'
    ttrpc = '[plugins."io.containerd.server.v1.ttrpc"]' if version >= 4 else '[ttrpc]'
    lines += ['', '[plugins."io.containerd.internal.v1.opt"]', f'path = {quote(workdir / "opt")}',
              '', grpc, f'address = {quote(workdir / "containerd.sock")}',
              '', ttrpc, f'address = {quote(workdir / "containerd.sock.ttrpc")}']
    if version >= 4:
        socket_dir = workdir / 'shim-sockets'
        if len(os.fsencode(socket_dir)) > 42:
            raise ValueError('Use a shorter WORKDIR: the Linux shim socket directory is limited to 42 bytes.')
        lines += ['', '[plugins."io.containerd.server.v1.debug"]', f'address = {quote(workdir / "debug.sock")}']
        lines += ['', '[plugins."io.containerd.shim.v1.manager"]', f'socket_dir = {quote(socket_dir)}']
    return '\n'.join(lines) + '\n'


def prepare(binary, workdir, busybox=Path('/bin/busybox')):
    if any(kind == 'daemon' for _, kind in processes(binary, workdir)):
        raise ValueError('This daemon is already running; stop it before launching another session.')
    workdir.mkdir(parents=True, exist_ok=True)
    config = workdir / 'config.toml'
    if not config.exists():
        defaults = subprocess.check_output([str(binary), 'config', 'default'], text=True)
        version = tomllib.loads(defaults)['version']
        text = configuration(version, workdir)
        with config.open('x') as output:
            output.write(text)
        config.chmod(0o600)
    rootfs = workdir / 'rootfs'
    if not rootfs.exists():
        if not busybox.is_file():
            raise ValueError('Install Ubuntu busybox-static with dev.sh setup first.')
        with tempfile.TemporaryDirectory(prefix='.rootfs-', dir=workdir) as temporary:
            staging = Path(temporary)
            for name in ('bin', 'dev', 'proc', 'sys', 'tmp', 'etc'):
                (staging / name).mkdir()
            shutil.copy2(busybox, staging / 'bin/busybox')
            for applet in ('sh', 'sleep', 'echo', 'cat', 'true', 'uname', 'id', 'ls', 'ps'):
                (staging / 'bin' / applet).symlink_to('busybox')
            staging.rename(rootfs)
    print(f'Config: {config}\nRootfs: {rootfs}')


def stop(binary, workdir):
    for pid, kind in processes(binary, workdir):
        if kind != 'daemon':
            continue
        process = Path('/proc') / str(pid)
        try:
            identity = (process / 'stat').read_text().rsplit(')', 1)[1].split()[19]
            os.kill(pid, signal.SIGTERM)
        except (ProcessLookupError, FileNotFoundError):
            continue
        deadline = time.monotonic() + 15
        while process.exists():
            try:
                fields = (process / 'stat').read_text().rsplit(')', 1)[1].split()
            except FileNotFoundError:
                break
            if fields[0] == 'Z' or fields[19] != identity:
                break
            if time.monotonic() > deadline:
                raise ValueError(f'Daemon PID {pid} has not exited; resume or stop its debug session.')
            time.sleep(.1)
        print(f'Stopped daemon PID {pid}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('prepare', 'ps', 'stop'))
    parser.add_argument('binary', type=Path)
    parser.add_argument('workdir', type=Path)
    args = parser.parse_args()
    binary, workdir = args.binary.resolve(), args.workdir.resolve()
    try:
        if args.command == 'prepare':
            prepare(binary, workdir)
        elif args.command == 'stop':
            stop(binary, workdir)
        else:
            for pid, kind in processes(binary, workdir):
                print(f'{kind} PID: {pid}')
    except ValueError as error:
        parser.error(str(error))


if __name__ == '__main__':
    main()
