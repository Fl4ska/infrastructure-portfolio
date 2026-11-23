"""Shut down the VM reachable through its private QEMU monitor."""
import json
from pathlib import Path
import socket
import sys
import time


def execute(stream, command):
    stream.write(json.dumps({"execute": command}).encode() + b"\n")
    stream.flush()
    for line in stream:
        reply = json.loads(line)
        if "error" in reply:
            raise RuntimeError(reply["error"])
        if "return" in reply:
            return
    raise RuntimeError(f"QEMU closed its monitor during {command}")


def shutdown(path):
    if path.is_symlink():
        raise RuntimeError("QEMU monitor socket must not be a symlink")
    if not path.exists():
        return
    if not path.is_socket():
        raise RuntimeError("Expected a QEMU monitor socket")
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(str(path))
        with client.makefile("rwb") as stream:
            if "QMP" not in json.loads(stream.readline()):
                raise RuntimeError("Expected a QEMU QMP greeting")
            execute(stream, "qmp_capabilities")
            execute(stream, "system_powerdown")

    deadline = time.monotonic() + 90
    while path.exists() and time.monotonic() < deadline:
        time.sleep(1)
    if path.exists():
        raise RuntimeError("VM did not shut down. Its disk and SSH files were kept.")
    print("VM shut down through its private QMP monitor.")


if __name__ == "__main__":
    shutdown(Path(sys.argv[1]))
