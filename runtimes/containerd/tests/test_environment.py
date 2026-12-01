"""Verify containerd path isolation, process selection and user data preservation."""
import importlib.util
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / 'tools/environment.py'
spec = importlib.util.spec_from_file_location('containerd_environment', SCRIPT)
environment = importlib.util.module_from_spec(spec)
spec.loader.exec_module(environment)


class EnvironmentTests(unittest.TestCase):
    def test_config_versions_isolate_all_daemon_endpoints_and_data(self):
        workdir = Path('/var/tmp/ctrd-test')
        for version in (2, 3, 4):
            with self.subTest(version=version):
                config = tomllib.loads(environment.configuration(version, workdir))
                self.assertEqual(Path(config['root']).parent, workdir)
                self.assertEqual(Path(config['state']).parent, workdir)
                self.assertEqual(Path(config['debug']['address']).parent, workdir)
                self.assertEqual(Path(config['plugins']['io.containerd.internal.v1.opt']['path']).parent, workdir)
                for endpoint in ('grpc', 'ttrpc'):
                    section = config['plugins'][f'io.containerd.server.v1.{endpoint}'] if version == 4 else config[endpoint]
                    self.assertEqual(Path(section['address']).parent, workdir)
                self.assertIn('io.containerd.cri.v1.runtime', config['disabled_plugins'])
                self.assertIn('io.containerd.server.v1.grpc-tcp', config['disabled_plugins'])
                if version == 4:
                    self.assertEqual(config['plugins']['io.containerd.shim.v1.manager']['socket_dir'], str(workdir / 'shim-sockets'))

    def test_config_quotes_paths_and_rejects_an_overlong_shim_directory(self):
        directory = Path('/tmp/quote" dir')
        self.assertEqual(tomllib.loads(environment.configuration(4, directory))['root'], str(directory / 'root'))
        with self.assertRaisesRegex(ValueError, 'shorter WORKDIR'):
            environment.configuration(4, Path('/tmp') / ('x' * 50))
        with self.assertRaisesRegex(ValueError, 'Unsupported'):
            environment.configuration(5, Path('/tmp/test'))

    def test_prepare_copies_busybox_and_preserves_existing_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            workdir = root / 'work'
            busybox = root / 'busybox'
            busybox.write_bytes(b'test executable')
            busybox.chmod(0o755)
            with mock.patch.object(environment, 'processes', return_value=[]), \
                 mock.patch.object(environment.subprocess, 'check_output', return_value='version = 3\n') as defaults:
                environment.prepare(root / 'containerd', workdir, busybox)
                defaults.assert_called_once()
                config = workdir / 'config.toml'
                self.assertEqual(config.stat().st_mode & 0o777, 0o600)
                self.assertEqual((workdir / 'rootfs/bin/sh').readlink(), Path('busybox'))
                self.assertEqual((workdir / 'rootfs/bin/busybox').read_bytes(), busybox.read_bytes())
                config.write_text('user config\n')
                (workdir / 'rootfs/custom').write_text('user rootfs')
                defaults.reset_mock()
                busybox.unlink()
                environment.prepare(root / 'containerd', workdir, busybox)
                defaults.assert_not_called()
                self.assertEqual(config.read_text(), 'user config\n')
                self.assertEqual((workdir / 'rootfs/custom').read_text(), 'user rootfs')

    def test_prepare_rejects_a_second_daemon_before_changing_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            workdir = Path(temporary) / 'unused'
            with mock.patch.object(environment, 'processes', return_value=[(42, 'daemon')]):
                with self.assertRaisesRegex(ValueError, 'already running'):
                    environment.prepare(Path('/debug/bin/containerd'), workdir)
            self.assertFalse(workdir.exists())

    def test_process_selection_requires_our_binary_and_config_or_socket(self):
        with tempfile.TemporaryDirectory() as temporary:
            proc = Path(temporary)
            binary = Path('/debug/bin/containerd')
            workdir = Path('/var/tmp/ctrd-test')
            fixture = {
                11: [str(binary), '--config=' + str(workdir / 'config.toml')],
                12: [str(binary), '--config', str(workdir / 'config.toml')],
                13: [str(binary), '--config=/etc/containerd/config.toml'],
                14: ['/usr/bin/containerd', '--config=' + str(workdir / 'config.toml')],
                15: [str(binary.parent / 'containerd-shim-runc-v2'), '-namespace', 'test', '-address', str(workdir / 'containerd.sock')],
                16: [str(binary.parent / 'containerd-shim-runc-v2'), '-address', '/run/containerd/containerd.sock'],
                17: ['/bin/sh', '-c', str(binary), '--config=' + str(workdir / 'config.toml')],
            }
            for pid, arguments in fixture.items():
                (proc / str(pid)).mkdir()
                (proc / str(pid) / 'cmdline').write_bytes(('\0'.join(arguments) + '\0').encode())
            (proc / 'self').mkdir()
            self.assertEqual(environment.processes(binary, workdir, proc), [(11, 'daemon'), (12, 'daemon'), (15, 'shim')])


if __name__ == '__main__':
    unittest.main()
