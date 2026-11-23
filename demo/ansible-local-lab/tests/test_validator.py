import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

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

    def test_valid_ports_include_both_boundaries(self):
        for port in (1024, 8080, 65535):
            with self.subTest(port=port):
                path = self.write({**self.good, "port": port})
                self.assertEqual(module.validate(path), path.read_bytes())

    def test_unknown_field_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "extra": "unexpected"}))

    def test_non_local_bind_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "listen_host": "0.0.0.0"}))

    def test_bad_port_types_and_values_rejected_in_json(self):
        for port in (True, False, 8080.0, 8080.5, "8080", "bad", None, -1, 1023, 65536):
            with self.subTest(port=port):
                with self.assertRaisesRegex(ValueError, "port must be"):
                    module.validate(self.write({**self.good, "port": port}))

    def test_unknown_log_level_rejected(self):
        with self.assertRaises(ValueError):
            module.validate(self.write({**self.good, "log_level": "debug"}))

    def test_invalid_json_rejected(self):
        self.path.write_text("{not JSON", encoding="utf-8")
        with self.assertRaises(json.JSONDecodeError):
            module.validate(self.path)


class LabPathTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        fake_script = root / "lab" / "scripts" / "config_ops.py"
        self.state = fake_script.parents[1] / ".state"
        self.state.mkdir(parents=True)
        self.outside = root / "outside"
        self.outside.mkdir()
        fixture = patch.object(module, "__file__", str(fake_script))
        fixture.start()
        self.addCleanup(fixture.stop)

    def symlink(self, path, target):
        try:
            path.symlink_to(target, target_is_directory=True)
        except (OSError, NotImplementedError) as exc:
            self.skipTest(f"symlink creation unavailable: {exc}")

    def test_cli_accepts_new_path_inside_state(self):
        target = self.state / "staging" / "service.json"
        self.assertEqual(module.lab_path(str(target)), target)

    def test_cli_rejects_outside_path_and_parent_traversal(self):
        for target in (self.outside / "service.json", self.state / ".." / "service.json"):
            with self.subTest(target=target):
                with self.assertRaisesRegex(ValueError, "inside the local .state"):
                    module.lab_path(str(target))

    def test_cli_rejects_state_root_as_file(self):
        with self.assertRaisesRegex(ValueError, "inside the local .state"):
            module.lab_path(str(self.state))

    def test_cli_rejects_symlinked_state_root(self):
        self.state.rmdir()
        self.symlink(self.state, self.outside)
        with self.assertRaisesRegex(ValueError, "symlink is not allowed"):
            module.lab_path(str(self.state / "service.json"))

    def test_cli_rejects_symlink_to_outside_or_inside_location(self):
        inside = self.state / "real"
        inside.mkdir()
        for name, destination in (("outside-link", self.outside), ("inside-link", inside)):
            link = self.state / name
            self.symlink(link, destination)
            with self.subTest(name=name):
                with self.assertRaisesRegex(ValueError, "symlink is not allowed"):
                    module.lab_path(str(link / "service.json"))

    def test_rollback_cli_rejects_identical_paths(self):
        target = str(self.state / "service.json")
        with self.assertRaisesRegex(ValueError, "distinct file paths"):
            module.main(["config_ops.py", "rollback", target, target])
