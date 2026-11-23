"""Controller-side tests. No SSH commands or VM processes are started."""
import ast
from io import BytesIO
from pathlib import Path
import re
import unittest

from jinja2 import Environment, StrictUndefined
import yaml

LAB = Path(__file__).resolve().parents[1]
QMP_MODULE = LAB / "scripts/qmp_shutdown.py"


class LabTests(unittest.TestCase):
    def test_sources_parse(self):
        for path in (*LAB.rglob("*.yml"), LAB.parents[1] / ".github/workflows/linux-service-static.yml"):
            with self.subTest(path=path.name):
                self.assertIsInstance(yaml.load(path.read_bytes(), Loader=yaml.BaseLoader), (list, dict))
        for path in (*LAB.glob("scripts/*.py"), *LAB.glob("tests/*.py")):
            with self.subTest(path=path.name):
                ast.parse(path.read_bytes(), filename=str(path))

    def test_nginx_template_marks_the_revision_and_virtual_host(self):
        template = Environment(undefined=StrictUndefined).from_string(
            (LAB / "templates/nginx.conf.j2").read_text(encoding="utf-8")
        )
        values = dict(
            lab_revision="v2",
            lab_listen_address="0.0.0.0",
            lab_listen_port=18080,
            lab_server_name="portfolio.test",
        )
        good = template.render(lab_fault="none", **values)
        bad_http = template.render(lab_fault="http503", **values)
        bad_syntax = template.render(lab_fault="syntax", **values)
        self.assertIn("# portfolio_revision=v2", good)
        self.assertIn("listen 0.0.0.0:18080 default_server;", good)
        self.assertIn("server_name portfolio.test;", good)
        self.assertIn('return 200 "portfolio-nginx revision=v2\\n";', good)
        self.assertEqual(good.replace("return 200", "return 503"), bad_http)
        self.assertNotIn("portfolio_deliberately_invalid", good)
        self.assertIn("portfolio_deliberately_invalid on;", bad_syntax)

    def test_qmp_ignores_events_and_reports_command_errors(self):
        module = {"__name__": "qmp_shutdown_test"}
        exec(compile(QMP_MODULE.read_bytes(), str(QMP_MODULE), "exec"), module)

        class Monitor(BytesIO):
            commands = []
            def write(self, contents):
                self.commands.append(contents)

        stream = Monitor(b'{"event":"POWERDOWN"}\n{"return":{}}\n')
        module["execute"](stream, "system_powerdown")
        self.assertIn(b'"system_powerdown"', stream.commands[-1])
        with self.assertRaisesRegex(RuntimeError, "GenericError"):
            module["execute"](Monitor(b'{"error":{"class":"GenericError"}}\n'), "system_powerdown")

    def test_public_evidence_has_no_private_material_or_host_paths(self):
        prohibited = re.compile(
            r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"
            r"|(?:ssh-ed25519|ssh-rsa) [A-Za-z0-9+/]{35,}"
            r"|(?i:\bBearer )\S+"
            r"|/(?:mnt/c/Users/|home/|var/tmp/portfolio-p1\.)",
        )
        for path in (LAB / "evidence").glob("*"):
            if path.is_file():
                with self.subTest(path=path.name):
                    self.assertIn(path.suffix, {".md", ".txt"})
                    self.assertIsNone(prohibited.search(path.read_text(encoding="utf-8")))


if __name__ == "__main__":
    unittest.main()
