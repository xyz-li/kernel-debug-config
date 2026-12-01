#!/usr/bin/env python3
"""Prepare a static BusyBox OCI bundle without replacing existing user data."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


def prepare(binary, bundle, busybox, arguments):
    if (bundle / 'config.json').exists():
        print(f'Bundle exists; preserving {bundle}')
        return
    if bundle.exists() and any(bundle.iterdir()):
        raise ValueError(f'Refusing to replace a nonempty bundle: {bundle}')
    if not busybox.is_file():
        raise ValueError('Install Ubuntu busybox-static with dev.sh setup first')
    bundle.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.runc-bundle-', dir=bundle.parent) as temporary:
        staging = Path(temporary)
        subprocess.run([str(binary), 'spec', '--bundle', str(staging)], check=True)
        config = json.loads((staging / 'config.json').read_text())
        config['process']['terminal'] = False
        config['process']['args'] = arguments or ['/bin/sh', '-c', 'echo runc-ready; exec sleep 300']
        config['process']['cwd'] = '/'
        config['process']['env'] = ['PATH=/bin', 'TERM=xterm']
        config['hostname'] = 'runc-debug'
        config['root'] = {'path': 'rootfs', 'readonly': True}
        rootfs = staging / 'rootfs'
        for directory in ('bin', 'dev', 'proc', 'sys', 'tmp', 'etc'):
            (rootfs / directory).mkdir(parents=True)
        shutil.copy2(busybox, rootfs / 'bin/busybox')
        for applet in ('sh', 'sleep', 'echo', 'cat', 'true', 'uname', 'id', 'ls', 'ps'):
            (rootfs / 'bin' / applet).symlink_to('busybox')
        (staging / 'config.json').write_text(json.dumps(config, indent=2) + '\n')
        if bundle.exists():
            bundle.rmdir()
        staging.rename(bundle)
    print(f'Prepared OCI bundle: {bundle}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--busybox', type=Path, default=Path('/bin/busybox'))
    parser.add_argument('binary', type=Path)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('arguments', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    try:
        prepare(args.binary.resolve(), args.bundle.resolve(), args.busybox, args.arguments)
    except ValueError as error:
        parser.error(str(error))


if __name__ == '__main__':
    main()
