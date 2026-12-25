"""Drive Compose log filtering through a PTY and disposable engine socket."""
import json
import os
from pathlib import Path
import pty
import select
import socket
import subprocess
import sys
import tempfile
import time

from progress_test import log_frame, respond, resize


def until(master, marker):
    deadline = time.monotonic() + 4
    data = b""
    while marker not in data:
        left = deadline - time.monotonic()
        assert left > 0 and select.select([master], [], [], left)[0], (marker, data)
        packet = os.read(master, 4096)
        assert packet and len(data) < 65536
        data += packet
    return data


def exercise(binary, root, listener):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock", TERM="xterm-256color")
    args = [binary, "compose", "-p", "demo"]
    for flags in (["up", "-d"], ["logs"], ["logs", "-f"], ["--progress=json", "logs", "-f"]):
        result = subprocess.run([*args, *flags, "--log-filter"], env=env, cwd=root,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=4)
        assert result.returncode == 1 and not result.stdout, result
        assert result.stderr.startswith(b"error  wick compose ") and b"required)." in result.stderr, result
        assert b"See wick help compose " in result.stderr, result
    containers = []
    for i, (service, number) in enumerate([("api", 1), ("api", 2), ("db", 1)]):
        owner = dict(project="demo", service=service, number=number, hash="c"*64)
        containers.append(dict(id="abc"[i]*64, name=f"demo-{service}-{number}", owner=owner,
                               state="running", digest=None, private=False, published=False, bound=False))
    master, slave = pty.openpty()
    resize(slave, 100)
    streams = []
    proc = subprocess.Popen([*args, "logs", "-f", "--log-filter"], env=env, cwd=root,
                            stdin=slave, stdout=slave, stderr=slave)
    try:
        with respond(listener, b"/wick/compose/v1") as conn:
            conn.sendall(json.dumps(dict(capacity=32, containers=containers, images=[], volumes=False,
                                         publish=False, export_path=None, writable=False)).encode())
        for record in containers:
            streams.append(respond(listener, b"/containers/" + record["id"].encode() + b"/logs?"))
        api, replica, db = streams
        until(master, b"press Enter")
        os.write(master, b"/?\n")
        listing = until(master, b"/db")
        assert listing.count(b"/api") == 1
        os.write(master, b"/api\n")
        until(master, b"Showing only api")
        db.sendall(log_frame(1, b"hidden") + log_frame(2, b"muted\n"))
        api.sendall(log_frame(1, b"ready\n"))
        replica.sendall(log_frame(2, b"second\n"))
        os.write(master, b"/absent\n")
        data = until(master, b"Unknown filter")
        for marker in (b"ready", b"second"):
            if marker not in data:
                data += until(master, marker)
        assert b"hidden" not in data and b"muted" not in data
        os.write(master, b"/\n")
        until(master, b"Showing all services")
        db.sendall(log_frame(1, b"tail\nvisible\n"))
        data = until(master, b"visible")
        assert b"tail" not in data and b"db-1" in data
        for stream in streams:
            stream.close()
        assert proc.wait(timeout=4) == 0
    finally:
        for stream in streams:
            stream.close()
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        os.close(master)
        os.close(slave)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as server:
        home = Path(directory)
        (home / "compose.yaml").write_text("services: {db: {image: alpine}, api: {image: alpine}}\n")
        server.bind(str(home / "sock"))
        server.settimeout(5)
        server.listen()
        exercise(Path(sys.argv[1]).resolve(), home, server)
    print("Interactive filtering, replicas, split lines and non-interactive rejection passed")
