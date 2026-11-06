import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/config_ops.py"
spec = importlib.util.spec_from_file_location("config_ops_deploy", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class DeployTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.candidate = root / "stage" / "service.json"
        self.live = root / "live" / "service.json"
        self.backup = root / "backup" / "service.json"
        self.candidate.parent.mkdir()
        self.payload = {
            "service": "portfolio-demo", "listen_host": "127.0.0.1",
            "port": 8080, "log_level": "info"
        }

    def write(self, port):
        self.candidate.write_text(
            json.dumps({**self.payload, "port": port}), encoding="utf-8"
        )

    def test_apply_idempotence_and_rollback(self):
        self.write(8080)
        self.assertEqual(module.apply(self.candidate, self.live, self.backup), "APPLIED")
        self.assertEqual(module.apply(self.candidate, self.live, self.backup), "UNCHANGED")
        self.assertFalse(self.backup.exists())
        self.write(8081)
        self.assertEqual(module.apply(self.candidate, self.live, self.backup), "APPLIED")
        self.assertEqual(json.loads(self.backup.read_text())["port"], 8080)
        self.assertEqual(module.rollback(self.backup, self.live), "RESTORED")
        self.assertEqual(json.loads(self.live.read_text())["port"], 8080)
        self.assertEqual(module.rollback(self.backup, self.live), "UNCHANGED")

    def test_invalid_candidate_does_not_change_live(self):
        self.write(8080)
        module.apply(self.candidate, self.live, self.backup)
        before = self.live.read_bytes()
        self.write(100)
        with self.assertRaises(ValueError):
            module.apply(self.candidate, self.live, self.backup)
        self.assertEqual(self.live.read_bytes(), before)

    def test_broken_live_state_fails_closed(self):
        self.write(8080)
        module.apply(self.candidate, self.live, self.backup)
        self.live.write_text("broken", encoding="utf-8")
        self.write(8081)
        with self.assertRaises(json.JSONDecodeError):
            module.apply(self.candidate, self.live, self.backup)
        self.assertFalse(self.backup.exists())
        self.assertEqual(self.live.read_text(), "broken")

    def test_verify_detects_config_mismatch(self):
        self.write(8080)
        module.apply(self.candidate, self.live, self.backup)
        self.write(8081)
        with self.assertRaises(ValueError):
            module.verify(self.candidate, self.live)

    def test_rollback_requires_backup(self):
        with self.assertRaises(FileNotFoundError):
            module.rollback(self.backup, self.live)


if __name__ == "__main__":
    unittest.main()
