from contextlib import closing
import json
from pathlib import Path
import sqlite3
from tempfile import TemporaryDirectory
import unittest

from recovery import DB, MANIFEST, RecoveryError, build_bundle, live_source, manifest_for, restore


class RestoreTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bundle = self.root / "bundle"
        self.destination = self.root / "restored"

    def snapshot(self, revision=2):
        source = self.root / "live.sqlite"
        with live_source(source, revision) as writer:
            if revision == 2:
                self.assertGreater(Path(f"{source}-wal").stat().st_size, 32)
            build_bundle(writer, self.bundle)

    def rewrite_manifest(self, manifest):
        (self.bundle / MANIFEST).write_text(json.dumps(manifest), encoding="utf-8")

    def rejects(self, reason):
        with self.assertRaisesRegex(RecoveryError, f"^{reason}"):
            restore(self.bundle, self.destination, 2)
        self.assertFalse(self.destination.exists())

    def test_recovers_contents_of_committed_wal(self):
        self.snapshot()
        revision, rows, ready_units = restore(self.bundle, self.destination, 2)
        self.assertEqual(revision, 2)
        self.assertEqual(rows, (("A-100", "ready", 7), ("B-200", "queued", 2), ("C-300", "ready", 4)))
        self.assertEqual(ready_units, 11)
        self.assertEqual((self.destination / DB).read_bytes(), (self.bundle / DB).read_bytes())

    def test_truncated_file_rejected(self):
        self.snapshot()
        with (self.bundle / DB).open("r+b") as snapshot:
            snapshot.truncate(64)
        self.rejects("SIZE_MISMATCH")

    def test_rejects_same_size_with_wrong_hash(self):
        self.snapshot()
        with (self.bundle / DB).open("r+b") as snapshot:
            snapshot.seek(-1, 2)
            last_byte = snapshot.read(1)
            snapshot.seek(-1, 2)
            snapshot.write(bytes([last_byte[0] ^ 1]))
        self.rejects("SHA256_MISMATCH")

    def test_missing_snapshot_rejected(self):
        self.snapshot()
        (self.bundle / DB).unlink()
        self.rejects("SNAPSHOT_MISSING")

    def test_rejects_unlisted_bundle_file(self):
        self.snapshot()
        (self.bundle / "unexpected.txt").write_text("unexpected", encoding="utf-8")
        self.rejects("UNEXPECTED_BUNDLE_FILES")

    def test_manifest_must_describe_exact_file_and_valid_metadata(self):
        self.snapshot()
        original = (self.bundle / MANIFEST).read_bytes()
        good = json.loads(original)
        for bad in (
            {**good, "format": True},
            {"format": 1, "files": {"../other.sqlite": good["files"][DB]}},
            {"format": 1, "files": {DB: {"size": True, "sha256": "x"}}},
        ):
            with self.subTest(manifest=bad):
                self.rewrite_manifest(bad)
                self.rejects("MANIFEST_INVALID")
        (self.bundle / MANIFEST).write_text("{broken", encoding="utf-8")
        self.rejects("MANIFEST_INVALID")

    def test_corrupt_database_rejected_even_if_manifest_matches(self):
        self.snapshot()
        snapshot = self.bundle / DB
        damaged = b"x" + snapshot.read_bytes()[1:]
        snapshot.write_bytes(damaged)
        self.rewrite_manifest(manifest_for(damaged))
        self.rejects("SQLITE_INTEGRITY")

    def test_valid_but_older_snapshot_rejected(self):
        self.snapshot(revision=1)
        self.rejects("REVISION_MISMATCH: expected 2, got 1")

    def test_wrong_rows_rejected_even_with_current_revision(self):
        self.snapshot()
        snapshot = self.bundle / DB
        with closing(sqlite3.connect(snapshot)) as db, db:
            db.execute("UPDATE shipment SET units=8 WHERE code='A-100'")
        self.rewrite_manifest(manifest_for(snapshot.read_bytes()))
        self.rejects("SQL_CONTENT_MISMATCH")

    def test_never_overwrites_existing_destination(self):
        self.snapshot()
        self.destination.mkdir()
        existing = self.destination / DB
        existing.write_bytes(b"operator-owned")
        with self.assertRaises(FileExistsError):
            restore(self.bundle, self.destination, 2)
        self.assertEqual(existing.read_bytes(), b"operator-owned")
