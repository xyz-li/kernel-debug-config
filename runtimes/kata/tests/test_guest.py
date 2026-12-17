"""Check the OCI bundle and reject invalid assets without requiring KVM."""
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

TOOLS = Path(__file__).resolve().parents[1] / 'tools'


class GuestTests(unittest.TestCase):
    def test_guest_bundle_and_existing_config(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / 'bundle'
            busybox = Path(directory) / 'busybox'
            busybox.write_bytes(b'fixture')
            script = TOOLS / 'bundle.py'
            with patch.object(sys, 'argv', [str(script), str(bundle), '--guest']), \
                 patch('pathlib.Path.is_file', return_value=True), \
                 patch('shutil.copy2', side_effect=lambda _, dest: dest.write_bytes(busybox.read_bytes())):
                runpy.run_path(str(script))
            config = bundle / 'config.json'
            spec = json.loads(config.read_text())
            self.assertIn('boot_id', spec['process']['args'][-1])
            self.assertIn('capabilities', spec['process'])
            self.assertIn('resources', spec['linux'])
            self.assertEqual(spec['linux']['cgroupsPath'], 'kata-debug-vm')
            self.assertTrue((bundle / 'rootfs/bin/uname').is_symlink())
            config.write_text('existing')
            subprocess.run([sys.executable, script, bundle], check=True)
            self.assertEqual(config.read_text(), 'existing')

    def test_firecracker_rejects_initrd_only(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'configuration.toml'
            asset = json.dumps(sys.executable)
            config.write_text(f'[hypervisor.firecracker]\npath={asset}\nkernel={asset}\ninitrd={asset}\n')
            result = subprocess.run([sys.executable, TOOLS / 'check_kata_vm.py', config],
                                    text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('requires a Guest image', result.stderr)
