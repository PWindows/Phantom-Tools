"""Run on Windows or Linux: python tests/guest_checks.py (requires PyYAML)."""
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import yaml


def module(name):
    source = Path(__file__).resolve().parents[1] / "provision" / "guest" / (name + ".py")
    spec = importlib.util.spec_from_file_location("guest_" + name, source)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


class GuestChecks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.tree = Path(self.temp.name)
        (self.tree / "etc/phantom-tools").mkdir(parents=True)
        (self.tree / "etc/pelican").mkdir()
        (self.tree / "etc/phantom-tools/network").write_text("192.168.247.1 192.168.247.2 eth0\n")
        self.identity = "11223344-1234-4567-8901-123456789abc"
        self.config = {"uuid": self.identity, "token": "test-token", "token_id": "test-id",
                       "allowed_mounts": ["/"], "remote": "http://127.0.0.1"}
        self.dest = self.tree / "etc/pelican/config.yml"
        self.importer = module("import-config")
        self.drainer = module("drain")

    def mapped(self, path):
        return self.tree / path.lstrip("/")

    def invoke_import(self):
        with patch.object(self.importer, "Path", side_effect=self.mapped), \
                patch("sys.stdin", io.StringIO(json.dumps(self.config))), \
                patch.object(self.importer.subprocess, "run") as systemctl:
            self.importer.import_config(self.identity)
            return systemctl.call_args_list

    def test_registration(self):
        self.invoke_import()
        saved = yaml.safe_load(self.dest.read_text())
        self.assertEqual(saved["token"], "test-token")
        self.assertEqual(saved["allowed_mounts"], [])
        self.assertEqual(saved["remote"], "http://192.168.247.1:18080")
        self.assertFalse(saved["docker"]["network"]["enable_icc"])
        self.assertEqual(len(self.invoke_import()), 1)

    def test_identity_mismatch(self):
        self.config["uuid"] = "44884488-1234-4567-8901-123456789abc"
        with self.assertRaises(ValueError):
            self.invoke_import()
        self.assertFalse(self.dest.exists())

    def test_unmanaged_config(self):
        self.dest.write_text("unmanaged")
        with self.assertRaises(RuntimeError):
            self.invoke_import()
        self.assertEqual(self.dest.read_text(), "unmanaged")

    def test_unregistered_drain_rejects_unknown_workload(self):
        with patch.object(self.drainer, "Path", side_effect=self.mapped), \
                patch.object(self.drainer, "active_containers", return_value={"other"}):
            with self.assertRaises(RuntimeError):
                self.drainer.drain()


if __name__ == "__main__":
    unittest.main()
