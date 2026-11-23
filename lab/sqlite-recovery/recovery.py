"""Create and verify one synthetic SQLite recovery bundle, offline."""
from contextlib import closing, contextmanager
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import stat
from tempfile import TemporaryDirectory

DB = "shipments.sqlite"
MANIFEST = "manifest.json"
ROWS = {
    1: (("A-100", "ready", 3), ("B-200", "queued", 2)),
    2: (("A-100", "ready", 7), ("B-200", "queued", 2), ("C-300", "ready", 4)),
}


class RecoveryError(Exception):
    """A bundle failed an explicit validation gate."""


@contextmanager
def live_source(path, revision):
    """Leave the writer open with committed changes in the WAL."""
    with closing(sqlite3.connect(path)) as source:
        source.execute("PRAGMA journal_mode=WAL")
        source.execute("PRAGMA wal_autocheckpoint=0")
        with source:
            source.execute("CREATE TABLE shipment(code TEXT PRIMARY KEY, status TEXT, units INTEGER)")
            source.executemany("INSERT INTO shipment VALUES (?, ?, ?)", ROWS[1])
            source.execute("PRAGMA user_version=1")
        source.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        if revision == 2:
            with source:
                source.execute("UPDATE shipment SET units=7 WHERE code='A-100'")
                source.execute("INSERT INTO shipment VALUES ('C-300', 'ready', 4)")
                source.execute("PRAGMA user_version=2")
        yield source


def manifest_for(data):
    return {
        "format": 1,
        "files": {DB: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}},
    }


def build_bundle(source, bundle):
    bundle.mkdir(mode=0o700)
    snapshot = bundle / DB
    with closing(sqlite3.connect(snapshot)) as target:
        source.backup(target)
        # The bundle contains a standalone database, with no WAL sidecar.
        if target.execute("PRAGMA journal_mode=DELETE").fetchone() != ("delete",):
            raise RecoveryError("SNAPSHOT_JOURNAL_MODE")
    (bundle / MANIFEST).write_text(
        json.dumps(manifest_for(snapshot.read_bytes()), indent=2) + "\n", encoding="utf-8"
    )


def read_bundle_file(path, missing):
    try:
        info = path.lstat()
    except FileNotFoundError as exc:
        raise RecoveryError(missing) from exc
    if not stat.S_ISREG(info.st_mode):
        raise RecoveryError(f"NOT_A_REGULAR_FILE: {path.name}")
    return path.read_bytes()


def checked_payload(bundle):
    raw_manifest = read_bundle_file(bundle / MANIFEST, "MANIFEST_MISSING")
    try:
        manifest = json.loads(raw_manifest)
    except (ValueError, UnicodeError) as exc:
        raise RecoveryError("MANIFEST_INVALID: malformed JSON") from exc
    if (
        not isinstance(manifest, dict)
        or set(manifest) != {"format", "files"}
        or type(manifest["format"]) is not int
        or manifest["format"] != 1
        or not isinstance(manifest["files"], dict)
        or set(manifest["files"]) != {DB}
    ):
        raise RecoveryError("MANIFEST_INVALID: unexpected format or file inventory")
    record = manifest["files"][DB]
    if (
        not isinstance(record, dict)
        or set(record) != {"size", "sha256"}
        or type(record["size"]) is not int
        or record["size"] <= 0
        or not isinstance(record["sha256"], str)
        or not re.fullmatch(r"[0-9a-f]{64}", record["sha256"])
    ):
        raise RecoveryError("MANIFEST_INVALID: unexpected file metadata")

    data = read_bundle_file(bundle / DB, "SNAPSHOT_MISSING")
    if len(data) != record["size"]:
        raise RecoveryError("SIZE_MISMATCH")
    if hashlib.sha256(data).hexdigest() != record["sha256"]:
        raise RecoveryError("SHA256_MISMATCH")
    if {path.name for path in bundle.iterdir()} != {DB, MANIFEST}:
        raise RecoveryError("UNEXPECTED_BUNDLE_FILES")
    return data


def verify_payload(path, expected_revision):
    with closing(sqlite3.connect(f"{path.resolve().as_uri()}?mode=ro&immutable=1", uri=True)) as db:
        try:
            if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                raise RecoveryError("SQLITE_INTEGRITY")
            (revision,) = db.execute("PRAGMA user_version").fetchone()
        except sqlite3.DatabaseError as exc:
            raise RecoveryError("SQLITE_INTEGRITY") from exc
        if revision != expected_revision:
            raise RecoveryError(f"REVISION_MISMATCH: expected {expected_revision}, got {revision}")
        try:
            rows = tuple(db.execute("SELECT code, status, units FROM shipment ORDER BY code"))
            (ready_units,) = db.execute("SELECT SUM(units) FROM shipment WHERE status='ready'").fetchone()
        except sqlite3.DatabaseError as exc:
            raise RecoveryError("SQL_CONTENT_MISMATCH: expected shipment query failed") from exc

    expected = ROWS[expected_revision]
    expected_units = sum(units for _, status, units in expected if status == "ready")
    if rows != expected or ready_units != expected_units:
        raise RecoveryError("SQL_CONTENT_MISMATCH: shipment rows or ready total")
    return revision, rows, ready_units


def restore(bundle, destination, expected_revision):
    """Verify in fresh staging, then move the verified file into a new destination."""
    data = checked_payload(bundle)
    with TemporaryDirectory(prefix=".sqlite-recovery-", dir=destination.parent) as staged_dir:
        staging = Path(staged_dir) / DB
        staging.write_bytes(data)
        result = verify_payload(staging, expected_revision)

        # mkdir fails if a destination already exists, preserving its contents.
        destination.mkdir(mode=0o700)
        try:
            staging.rename(destination / DB)
        except OSError:
            destination.rmdir()
            raise
    return result


def main():
    with TemporaryDirectory(prefix="portfolio-sqlite-") as temp:
        root = Path(temp)
        source = root / "live.sqlite"
        bundle = root / "bundle"
        with live_source(source, 2) as writer:
            if Path(f"{source}-wal").stat().st_size <= 32:
                raise RecoveryError("EXPECTED_COMMITTED_WAL_FRAMES")
            build_bundle(writer, bundle)
            print("PASS snapshot: SQLite backup API with committed WAL frames and an open writer")
        revision, rows, ready_units = restore(bundle, root / "verified", expected_revision=2)
        print(f"PASS manifest size, SHA-256 and integrity_check; data revision={revision}")
        for code, status, units in rows:
            print(f"shipment {code} {status} units={units}")
        print(f"PASS SQL contents: {len(rows)} shipment rows, ready_units={ready_units}")


if __name__ == "__main__":
    try:
        main()
    except (RecoveryError, OSError, sqlite3.DatabaseError) as exc:
        raise SystemExit(f"FAIL: {exc}") from exc
