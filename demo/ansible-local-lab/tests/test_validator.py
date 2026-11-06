import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/config_ops.py"
spec = importlib.util.spec_from_file_location("config_ops", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ValidateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / "candidate.json"
        self.good = {
            "service": "portfolio-demo",
            "listen_host": "127.0.0.1",
            "port": 8080,
            "log_level": "info",
        }

    def write(self, obj):
        self.path.write_text(json.dumps(obj), encoding="utf-8")
        return self.path

    def test_valid_configuration(self):
        self.assertTrue(module.validate(self.write(self.good)))

    def test_unknown_field_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "extra": "unexpected"}))

    def test_non_local_bind_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "listen_host": "0.0.0.0"}))

    def test_bool_port_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "port": True}))

    def test_privileged_port_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "port": 443}))

    def test_unknown_log_level_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "log_level": "debug"}))

    def test_invalid_json_rejected(self):
        self.path.write_text("{not JSON", encoding="utf-8")
        with self.assertRaises(json.JSONDecodeError):
            module.validate(self.path)

    def test_cli_rejects_path_outside_state(self):
        with self.assertRaises(ValueError):
            module.lab_path(str(self.path))

    def test_cli_accepts_path_inside_state(self):
        state = SCRIPT.parent.parent / ".state" / "staging"
        path = module.lab_path(str(state / "service.json"))
        self.assertTrue(path.is_relative_to((SCRIPT.parent.parent / ".state").resolve()))

    def test_cli_rejects_symlink_escape(self):
        state = SCRIPT.parent.parent / ".state"
        state.mkdir(parents=True, exist_ok=True)
        link = state / "outside-test-symlink"
        try:
            link.symlink_to(Path(self.tmp.name), target_is_directory=True)
        except (OSError, NotImplementedError):
            self.skipTest("symlink creation unavailable")
        try:
            with self.assertRaises(ValueError):
                module.lab_path(str(link / "service.json"))
        finally:
            link.unlink()


if __name__ == "__main__":
    unittest.main()
