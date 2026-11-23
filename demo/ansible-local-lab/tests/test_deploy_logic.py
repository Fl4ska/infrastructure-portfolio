import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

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
        data = json.dumps({**self.payload, "port": port}).encode("utf-8")
        self.candidate.write_bytes(data)
        return data

    def deploy_pair(self):
        original = self.write(8080)
        module.apply(self.candidate, self.live, self.backup)
        updated = self.write(8081)
        module.apply(self.candidate, self.live, self.backup)
        return original, updated

    def test_first_apply_and_unchanged_second_apply(self):
        data = self.write(8080)
        self.assertEqual(module.apply(self.candidate, self.live, self.backup), "APPLIED")
        self.assertEqual(self.live.read_bytes(), data)
        self.assertFalse(self.backup.exists())
        self.assertEqual(module.apply(self.candidate, self.live, self.backup), "UNCHANGED")
        self.assertEqual(self.live.read_bytes(), data)
        self.assertFalse(self.backup.exists())

    def test_update_saves_original_bytes_and_rollback_is_idempotent(self):
        original, updated = self.deploy_pair()
        self.assertEqual(self.live.read_bytes(), updated)
        self.assertEqual(self.backup.read_bytes(), original)
        self.assertEqual(module.rollback(self.backup, self.live), "RESTORED")
        self.assertEqual(module.rollback(self.backup, self.live), "UNCHANGED")
        self.assertEqual(self.live.read_bytes(), original)
        self.assertEqual(self.backup.read_bytes(), original)

    def test_rollback_recovers_invalid_or_missing_live(self):
        original, _ = self.deploy_pair()
        for damaged in (b"broken JSON", b"\xff", b'{"port": 8080}', None):
            with self.subTest(damaged=damaged):
                if damaged is None:
                    self.live.unlink()
                else:
                    self.live.write_bytes(damaged)
                self.assertEqual(module.rollback(self.backup, self.live), "RESTORED")
                self.assertEqual(self.live.read_bytes(), original)
                self.assertEqual(self.backup.read_bytes(), original)

    def test_invalid_backup_leaves_live_and_backup_intact(self):
        _, updated = self.deploy_pair()
        damaged = b"broken backup"
        self.backup.write_bytes(damaged)
        with self.assertRaises(json.JSONDecodeError):
            module.rollback(self.backup, self.live)
        self.assertEqual(self.live.read_bytes(), updated)
        self.assertEqual(self.backup.read_bytes(), damaged)

    def test_rollback_requires_backup_without_touching_live(self):
        data = self.write(8080)
        module.apply(self.candidate, self.live, self.backup)
        with self.assertRaisesRegex(FileNotFoundError, "no previous version"):
            module.rollback(self.backup, self.live)
        self.assertEqual(self.live.read_bytes(), data)

    def test_rollback_does_not_hide_live_read_error(self):
        original, updated = self.deploy_pair()
        read_bytes = Path.read_bytes

        def read_with_failure(path):
            if path == self.live:
                raise PermissionError("cannot read live")
            return read_bytes(path)

        with patch.object(Path, "read_bytes", read_with_failure):
            with self.assertRaisesRegex(PermissionError, "cannot read live"):
                module.rollback(self.backup, self.live)
        self.assertEqual(self.live.read_bytes(), updated)
        self.assertEqual(self.backup.read_bytes(), original)

    def test_rollback_replace_failure_keeps_files_and_cleans_temporary_file(self):
        original, updated = self.deploy_pair()
        with patch.object(module.os, "replace", side_effect=OSError("replace failed")):
            with self.assertRaisesRegex(OSError, "replace failed"):
                module.rollback(self.backup, self.live)
        self.assertEqual(self.live.read_bytes(), updated)
        self.assertEqual(self.backup.read_bytes(), original)
        self.assertEqual(list(self.live.parent.iterdir()), [self.live])

    def test_invalid_candidate_does_not_change_live_or_backup(self):
        original, updated = self.deploy_pair()
        self.write(100)
        with self.assertRaisesRegex(ValueError, "port must be"):
            module.apply(self.candidate, self.live, self.backup)
        self.assertEqual(self.live.read_bytes(), updated)
        self.assertEqual(self.backup.read_bytes(), original)

    def test_broken_live_state_fails_closed_on_apply(self):
        self.write(8080)
        module.apply(self.candidate, self.live, self.backup)
        damaged = b"broken"
        self.live.write_bytes(damaged)
        self.write(8081)
        with self.assertRaises(json.JSONDecodeError):
            module.apply(self.candidate, self.live, self.backup)
        self.assertFalse(self.backup.exists())
        self.assertEqual(self.live.read_bytes(), damaged)

    def test_verify_mismatch_preserves_files_for_explicit_rollback(self):
        original, updated = self.deploy_pair()
        self.assertEqual(module.verify(self.candidate, self.live), "VERIFIED")
        different = self.write(8082)
        with self.assertRaisesRegex(ValueError, "live state differs"):
            module.verify(self.candidate, self.live)
        self.assertEqual(self.candidate.read_bytes(), different)
        self.assertEqual(self.live.read_bytes(), updated)
        self.assertEqual(self.backup.read_bytes(), original)
