import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("go_tools", Path(__file__).resolve().parents[1] / "tools.py")
tools = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tools)


class GoSetupTests(unittest.TestCase):
    def test_latest_reuses_numeric_highest_stable_and_updates_link(self):
        releases = [{"version": "go1.28rc1", "stable": False},
                    {"version": "go1.27.9", "stable": True},
                    {"version": "go1.27.10", "stable": True}]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            link = root / "go-latest"
            link.symlink_to("go-1.27.9")
            binary = root / "go-1.27.10/bin/go"
            binary.parent.mkdir(parents=True)
            binary.touch()
            with patch.object(tools, "releases", return_value=releases), patch.object(tools.subprocess, "run") as run:
                tools.main("latest", root)
                run.assert_called_once_with([str(binary), "version"], check=True)
            self.assertTrue((link / "bin/go").samefile(binary))

    def test_pinned_cache_is_offline_and_does_not_move_latest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "go-1.27.3/bin/go"
            binary.parent.mkdir(parents=True)
            binary.touch()
            with patch.object(tools, "releases") as fetch, patch.object(tools.subprocess, "run"):
                tools.main("1.27.3", root)
                fetch.assert_not_called()
            self.assertFalse((root / "go-latest").is_symlink())
