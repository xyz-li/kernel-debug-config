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
