"""Check OCI bundle preparation, argument handling and preservation of user data."""
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'tools/bundle.py'
spec = importlib.util.spec_from_file_location('runc_bundle', SCRIPT)
bundle_tools = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bundle_tools)


class BundleTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.binary = self.root / 'runc'
        self.binary.write_text('''#!/usr/bin/env python3
import json
from pathlib import Path
import sys
assert sys.argv[1:3] == ['spec', '--bundle']
config = {'ociVersion': '1.2.0', 'process': {'terminal': True, 'args': ['sh'],
          'capabilities': {'bounding': ['CAP_CHOWN']}},
          'root': {}, 'mounts': [{'destination': '/proc', 'type': 'proc'}],
          'linux': {'namespaces': [{'type': 'pid'}, {'type': 'mount'}]}}
(Path(sys.argv[3]) / 'config.json').write_text(json.dumps(config))
''')
        self.binary.chmod(0o755)
        self.busybox = self.root / 'busybox'
        self.busybox.write_bytes(b'test busybox')
        self.busybox.chmod(0o755)
        self.bundle = self.root / 'bundle with spaces'

    def prepare(self, arguments=()):
        bundle_tools.prepare(self.binary, self.bundle, self.busybox, list(arguments))

    def test_custom_arguments_are_data_and_upstream_defaults_are_preserved(self):
        arguments = ['/bin/sh', '-c', 'echo "$HOME; no expansion"', '', 'two words']
        self.prepare(arguments)
        config = json.loads((self.bundle / 'config.json').read_text())
        self.assertEqual(config['process']['args'], arguments)
        self.assertFalse(config['process']['terminal'])
        self.assertEqual(config['process']['capabilities']['bounding'], ['CAP_CHOWN'])
        self.assertEqual(config['linux']['namespaces'], [{'type': 'pid'}, {'type': 'mount'}])
        self.assertEqual(config['mounts'], [{'destination': '/proc', 'type': 'proc'}])
        self.assertEqual(config['root']['path'], 'rootfs')
        self.assertEqual((self.bundle / 'rootfs/bin/busybox').read_bytes(), self.busybox.read_bytes())
        self.assertEqual((self.bundle / 'rootfs/bin/sh').readlink(), Path('busybox'))
        self.assertTrue((self.bundle / 'rootfs/bin/busybox').stat().st_mode & 0o111)

    def test_default_workload_is_noninteractive_and_stays_alive(self):
        self.prepare()
        config = json.loads((self.bundle / 'config.json').read_text())
        self.assertEqual(config['process']['args'], ['/bin/sh', '-c', 'echo runc-ready; exec sleep 300'])

    def test_existing_bundle_is_preserved_even_without_build_tools(self):
        self.prepare()
        config = self.bundle / 'config.json'
        config.write_text('{"user": "settings"}\n')
        self.binary.unlink()
        self.busybox.unlink()
        self.prepare(['/bin/true'])
        self.assertEqual(config.read_text(), '{"user": "settings"}\n')

    def test_nonempty_directory_without_a_config_is_not_overwritten(self):
        self.bundle.mkdir()
        marker = self.bundle / 'user-data'
        marker.write_text('keep')
        with self.assertRaisesRegex(ValueError, 'nonempty bundle'):
            self.prepare()
        self.assertEqual(marker.read_text(), 'keep')
        self.assertEqual(list(self.bundle.iterdir()), [marker])

    def test_failed_spec_generation_leaves_an_existing_empty_directory_intact(self):
        self.bundle.mkdir()
        self.binary.write_text('#!/bin/sh\nexit 23\n')
        with self.assertRaises(subprocess.CalledProcessError):
            self.prepare()
        self.assertEqual(list(self.bundle.iterdir()), [])
        self.assertFalse(list(self.root.glob('.runc-bundle-*')))


if __name__ == '__main__':
    unittest.main()
