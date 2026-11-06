#!/usr/bin/env python3
"""Validate, deploy and roll back a local demonstration configuration."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile


def validate(path: Path) -> bytes:
    data = path.read_bytes()
    obj = json.loads(data)
    if not isinstance(obj, dict) or set(obj) != {
        "service", "listen_host", "port", "log_level"
    }:
        raise ValueError("unexpected configuration keys")
    if obj["service"] != "portfolio-demo" or obj["listen_host"] != "127.0.0.1":
        raise ValueError("unexpected service or listen address")
    if type(obj["port"]) is not int or not 1024 <= obj["port"] <= 65535:
        raise ValueError("port must be an unprivileged integer")
    if obj["log_level"] not in ("info", "warning"):
        raise ValueError("invalid log level")
    return data


def atomic_write(dest: Path, contents: bytes) -> None:
    dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix=".candidate-", dir=str(dest.parent))
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(contents)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(name, 0o600)
        os.replace(name, dest)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def apply(candidate: Path, live: Path, backup: Path) -> str:
    new_data = validate(candidate)
    if live.exists():
        old_data = validate(live)
        if old_data == new_data:
            return "UNCHANGED"
        atomic_write(backup, old_data)
    atomic_write(live, new_data)
    return "APPLIED"


def verify(candidate: Path, live: Path) -> str:
    if validate(candidate) != validate(live):
        raise ValueError("live state differs from validated candidate")
    return "VERIFIED"


def rollback(backup: Path, live: Path) -> str:
    if not backup.is_file():
        raise FileNotFoundError("no previous version to restore")
    data = validate(backup)
    if live.is_file() and validate(live) == data:
        return "UNCHANGED"
    atomic_write(live, data)
    return "RESTORED"


def lab_path(arg: str) -> Path:
    """CLI only: do not accept destinations outside this lab's .state tree."""
    state_dir = Path(__file__).resolve().parents[1] / ".state"
    if state_dir.is_symlink():
        raise ValueError("lab state directory must not be a symlink")
    state = state_dir.resolve()
    target = Path(arg).resolve()
    if target == state or not target.is_relative_to(state):
        raise ValueError("file path must be inside the local .state directory")
    return target


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        raise ValueError("usage: config_ops.py MODE FILE [FILE...]")
    mode = argv[1]
    args = [lab_path(arg) for arg in argv[2:]]
    if mode == "validate" and len(args) == 1:
        validate(*args)
        result = "VALID"
    elif mode == "apply" and len(args) == 3:
        result = apply(*args)
    elif mode == "verify" and len(args) == 2:
        result = verify(*args)
    elif mode == "rollback" and len(args) == 2:
        result = rollback(*args)
    else:
        raise ValueError("invalid operation or argument count")
    print(result)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except (ValueError, OSError, json.JSONDecodeError) as exc:
        print(f"FAILED: {exc}", file=sys.stderr)
        sys.exit(2)
