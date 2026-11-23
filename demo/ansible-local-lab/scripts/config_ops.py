#!/usr/bin/env python3
"""Validate, deploy and roll back a local demonstration configuration."""
from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import sys
import tempfile


def read_regular_file(path: Path) -> bytes:
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError(f"expected a regular file: {path}")
    return path.read_bytes()


def validate(path: Path) -> bytes:
    data = read_regular_file(path)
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
    try:
        old_data = validate(live)
    except FileNotFoundError:
        pass
    else:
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
    try:
        data = validate(backup)
    except FileNotFoundError as exc:
        raise FileNotFoundError("no previous version to restore") from exc

    # Compare bytes without requiring the file being repaired to be valid JSON.
    try:
        live_data = read_regular_file(live)
    except FileNotFoundError:
        live_data = None
    if live_data == data:
        return "UNCHANGED"
    atomic_write(live, data)
    return "RESTORED"


def lab_path(arg: str, *, allow_state_root: bool = False) -> Path:
    """Reject paths outside this lab's state and symlinked state components."""
    state = Path(__file__).resolve().parents[1] / ".state"
    target = Path(arg).absolute()
    if (
        not target.is_relative_to(state)
        or ".." in target.relative_to(state).parts
        or (target == state and not allow_state_root)
    ):
        raise ValueError("file path must be inside the local .state directory")

    for component in (target, *target.parents):
        if component == state.parent:
            break
        try:
            mode = component.lstat().st_mode
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(mode):
            raise ValueError(f"symlink is not allowed in lab state: {component}")
    return target


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        raise ValueError("usage: config_ops.py MODE PATH [PATH...]")
    mode = argv[1]
    args = [lab_path(arg, allow_state_root=mode == "check-paths") for arg in argv[2:]]
    if len(set(args)) != len(args):
        raise ValueError("operation requires distinct file paths")
    if mode == "check-paths":
        print("PATHS_OK")
        return 0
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
    except (ValueError, OSError) as exc:
        print(f"FAILED: {exc}", file=sys.stderr)
        sys.exit(2)
