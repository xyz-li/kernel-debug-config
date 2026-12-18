"""Regression tests for the ARM64 Guest Image and its debug symbols."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


class GuestKernelTests(unittest.TestCase):
    def paths(self, work, **overrides):
        config = work / 'config.sh'
        config.write_bytes((ROOT / 'config.sh').read_bytes())
        env = dict(os.environ, WORKDIR=str(work))
        for key in ('KERNEL', 'VMLINUX'):
            env.pop(key, None)
        env.update(overrides)
        result = subprocess.run(
            ['bash', '-uc', 'source "$1"; printf "%s\\n" "$KERNEL" "$VMLINUX"', 'test', str(config)],
            env=env, text=True, check=True, capture_output=True)
        return result.stdout.splitlines()

    def test_default_ignores_legacy_cache_and_pairs_image_with_symbols(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'guest-Image').write_bytes(b'legacy kernel')
            tree = work / 'linux-6.18.68'
            self.assertEqual(self.paths(work), [str(tree / 'arch/arm64/boot/Image'), str(tree / 'vmlinux')])

    def test_custom_image_never_inherits_unrelated_symbols(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            self.assertEqual(self.paths(work, KERNEL='/custom/Image'), ['/custom/Image', ''])
            self.assertEqual(self.paths(work, KERNEL='/custom/Image', VMLINUX='/custom/vmlinux'),
                             ['/custom/Image', '/custom/vmlinux'])

    def test_f5_maps_guest_build_to_workspace_and_stops_at_entry(self):
        workspace = json.loads((ROOT / 'firecracker.code-workspace').read_text())
        guest = next(f['path'] for f in workspace['folders'] if f['name'] == 'guest-linux')
        configs = json.loads((ROOT / '.vscode/launch.json').read_text())['configurations']
        launch = next(c for c in configs if c['name'] == 'FC: Debug Guest Linux kernel')
        with tempfile.TemporaryDirectory() as directory:
            _, symbols = self.paths(Path(directory))
            tree = Path(symbols).parent.name
        self.assertEqual(Path(guest).name, tree)
        remote = '/var/tmp/fc-debug-config/' + tree
        self.assertEqual(launch['program'], remote + '/vmlinux')
        self.assertEqual(launch['sourceFileMap'][remote], {
            'editorPath': '${workspaceFolder}/' + guest, 'useForBreakpoints': True})
        self.assertTrue(launch['hardwareBreakpoints']['require'])
        self.assertEqual(launch['pipeTransport']['pipeArgs'], ['--guest-kernel'])
        self.assertEqual([c['text'] for c in launch['customLaunchSetupCommands']], [
            '-file-exec-and-symbols ' + launch['program'],
            '-target-select remote /var/tmp/fc-debug-config/gdb.socket',
            '-break-insert -h -t start_kernel'])
        tasks = json.loads((ROOT / '.vscode/tasks.json').read_text())['tasks']
        prepare = next(t for t in tasks if t['label'] == launch['preLaunchTask'])
        self.assertEqual(prepare['dependsOn'], 'FC: Build')
        self.assertEqual(prepare['command'], './dev.sh guest-source')

    def test_joint_launch_prepares_once_and_shares_guest_symbols(self):
        launch = json.loads((ROOT / '.vscode/launch.json').read_text())
        group = next(g for g in launch['compounds'] if g['name'] == 'FC: Joint Firecracker + Guest Linux')
        configs = {c['name']: c for c in launch['configurations']}
        standalone = configs['FC: Debug Guest Linux kernel']
        self.assertEqual(group['preLaunchTask'], standalone['preLaunchTask'])
        self.assertTrue(group['stopAll'])
        vmm, guest = (configs[name] for name in group['configurations'])
        for config, mode in ((vmm, '--joint-vmm'), (guest, '--joint-guest')):
            self.assertNotIn('preLaunchTask', config)
            self.assertTrue(config['presentation']['hidden'])
            self.assertEqual(config['pipeTransport']['pipeArgs'], [mode, '--guest-mode', 'liquidmetal'])
        self.assertEqual(vmm['program'], configs['FC: Boot microVM (Ubuntu Host)']['program'])
        for key in ('program', 'sourceFileMap', 'hardwareBreakpoints', 'launchCompleteCommand'):
            self.assertEqual(guest[key], standalone[key])
        self.assertEqual([c['text'] for c in guest['customLaunchSetupCommands']],
                         [c['text'].replace('/gdb.socket', '/joint-gdb.socket')
                          for c in standalone['customLaunchSetupCommands']])

    def test_guest_pipe_rejects_virtual_pid_signals(self):
        for mode in ('--guest-kernel', '--joint-guest'):
            for args in (['kill -5 1'], ['kill', '-5', '1']):
                result = subprocess.run([str(ROOT / 'gdb-pipe.sh'), mode, *args],
                                        text=True, capture_output=True)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout + result.stderr, '')

    def test_ci_rootfs_download_is_independent_of_kernel(self):
        spec = importlib.util.spec_from_file_location('artifacts', ROOT / 'artifacts.py')
        artifacts = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(artifacts)
        prefix = 'firecracker-ci/v1/'
        root = prefix + 'aarch64/ubuntu-24.04.squashfs'
        with tempfile.TemporaryDirectory() as directory, patch.object(sys, 'argv', ['artifacts.py', directory]), \
                patch.object(artifacts, 'listing', side_effect=[([], [prefix]), ([root], [])]), \
                patch.object(artifacts, 'download') as download:
            artifacts.main()
            download.assert_called_once_with(root, Path(directory) / 'ubuntu.squashfs')
            self.assertEqual(json.loads((Path(directory) / 'artifacts.json').read_text()), {'rootfs': root})
