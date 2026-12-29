#!/usr/bin/env python3
"""Synthetic owned neutral-protocol fixture for the actual Qt SyncProvider adapter.

Pass the path to the adapter test ELF built against the real libmysync.so.1.
No live provider, real dictionary data, TCP fallback, or app-owned secrets.
"""
import hashlib
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading

ACCOUNT = b"a" * 64
DEVICE = b"b" * 64
ROSTER = b"\x00\x02" + DEVICE + b"c" * 64
KEY = b"v1/" + DEVICE
RESOURCE = b"learning-v1"
LABEL = b"Learning"
SAMPLE = bytes(range(256)) * 128
TOKEN = "01" * 32

def recv_exact(conn, n):
    data = bytearray()
    while len(data) < n:
        part = conn.recv(n - len(data))
        if not part:
            raise AssertionError("truncated request")
        data.extend(part)
    return bytes(data)

def be(n):
    return struct.pack(">I", n)

def request(op, *fields):
    body = bytes([op]) + b"".join(be(len(value)) + value for value in fields)
    return b"\x02" + ACCOUNT + be(len(body)) + body

def value(data):
    return b"\x02" + be(len(data)) + data

def exchange(conn, expected, response=None, account=ACCOUNT, device=DEVICE):
    greeting = b"ORE1" + account + device
    for i in range(0, len(greeting), 19):
        conn.sendall(greeting[i:i + 19])
    if expected is None:
        assert conn.recv(1) == b"", "operation sent for changed account"
        return
    assert recv_exact(conn, len(expected)) == expected, "unexpected operation bytes"
    if response is not None:
        conn.sendall(response)

def run_case(elf, name):
    with tempfile.TemporaryDirectory(prefix="wkms-") as directory:
        base = Path(directory)
        center = base / "centeral"
        center.mkdir(mode=0o700)
        manifest = center / "endpoint.json"
        manifest.write_text(json.dumps({"port": 1, "token": TOKEN}) + "\n")
        manifest.chmod(0o600)
        digest = hashlib.sha256(b"MySync owned local resource endpoint v1\x00" + TOKEN.encode()).hexdigest()[:24]
        sockpath = center / ("resource-" + digest + ".sock")
        env = dict(os.environ, XDG_RUNTIME_DIR=str(base), XDG_CONFIG_HOME=str(base), HOME=str(base))
        env.pop("DISPLAY", None)
        env.pop("WAYLAND_DISPLAY", None)
        common = [(b"\x00", None), (request(7), value(ROSTER))]
        register = (request(1, RESOURCE, LABEL), b"\x01")
        get = request(2, RESOURCE, KEY)
        put = request(3, RESOURCE, KEY, SAMPLE)
        errors = []
        if name in ("offline", "cancel-before"):
            subprocess.run([elf, name], env=env, check=True, timeout=8)
            return
        if name == "normal":
            steps = common + [register, (get, b"\x03"), (get, value(b"")),
                              (get, value(SAMPLE)), (put, b"\x01"),
                              (request(3, RESOURCE, KEY, b""), b"\x01")]
        elif name == "unknown":
            # The request arrived, but no response: no replay socket may be opened.
            steps = common + [register, (put, None)]
        elif name in ("account-change", "device-change"):
            steps = common + [(None, None)]
        elif name == "cancel-after":
            steps = common + [register, (get, b"\x03"), (put, "cancel")]
        else:
            raise AssertionError(name)
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(sockpath))
            sockpath.chmod(0o600)
            server.listen(4)
            server.settimeout(4)
            def serve():
                try:
                    for expected, response in steps:
                        with server.accept()[0] as conn:
                            conn.settimeout(3)
                            if response == "cancel":
                                exchange(conn, expected)
                                assert conn.recv(1) == b"", "cancel did not close original FD"
                            else:
                                exchange(conn, expected, response,
                                         account=b"d" * 64 if expected is None and name == "account-change" else ACCOUNT,
                                         device=b"d" * 64 if expected is None and name == "device-change" else DEVICE)
                    # A replay, extra registration, oversized operation or cleanup request is a failure.
                    server.settimeout(0.4)
                    try:
                        conn, _ = server.accept()
                    except TimeoutError:
                        return
                    conn.close()
                    raise AssertionError("unexpected extra connection")
                except BaseException as exc:
                    errors.append(exc)
            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            try:
                subprocess.run([elf, name], env=env, check=True, timeout=8)
            finally:
                thread.join(5)
            assert not thread.is_alive(), "fixture did not finish"
            if errors:
                raise errors[0]

if __name__ == "__main__":
    executable = str(Path(sys.argv[1]).resolve())
    for scenario in ("normal", "unknown", "account-change", "device-change", "offline", "cancel-before", "cancel-after"):
        run_case(executable, scenario)
        print("PASS", scenario)
