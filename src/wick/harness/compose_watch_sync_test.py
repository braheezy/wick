"""Exercise Watch sync with real filesystem events and an isolated Engine socket."""
import io
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile

from compose_menu_test import IDENTITY, read_until, reply, reply_snapshot, request


def upload(listener):
    route = f"/v1.52/containers/{IDENTITY}/wick-watch/archive?path=/"
    conn, data = request(listener, "PUT", route)
    reply(conn, "200 OK")
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        return {item.name: archive.extractfile(item).read() if item.isfile() else None
                for item in archive}


def stream(listener, size):
    conn, _ = listener.accept()
    conn.settimeout(8)
    with conn, conn.makefile("rb") as reader:
        line = reader.readline()
        assert line.startswith(f"PUT /v1.52/containers/{IDENTITY}/wick-stream/archive?".encode()), line
        assert b"large" in line
        while (line := reader.readline()) != b"\r\n":
            assert line
        assert int(reader.readline(), 16) == 20
        assert struct.unpack("<QQI", reader.read(20)) == (size, 1700000000, 0o751)
        assert reader.read(2) == b"\r\n"
        received = 0
        while count := int(reader.readline(), 16):
            assert count <= 65536
            part = reader.read(count)
            received += len(part)
            assert reader.read(2) == b"\r\n"
        assert received == size and part.endswith(b"tail")
        assert reader.read(2) == b"\r\n"
        reply(conn, "200 OK")


def exercise(binary, home, listener):
    src = home / "src"
    src.mkdir()
    (src / "nested").mkdir()
    (src / "nested/data").write_text("hello")
    (src / "mounted").mkdir()
    (src / "mounted/private").write_text("hidden")
    for name in ("Dockerfile", ".lock.swp", "compose.override.yaml", "temp~", "4913"):
        (src / name).write_text("ignored")
    (home / "compose.yaml").write_text("""services:
  web:
    image: alpine:3.22
    volumes: ["./src/mounted:/mounted"]
    x-develop:
      watch:
        - {action: sync, path: ~/src, target: /work, x-initialSync: true}
        - {action: sync, path: src/mounted, target: /skip, initial_sync: true}
""")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    (home / "linked").symlink_to(src, target_is_directory=True)
    (home / "linked.yml").write_text("""services:
  web:
    image: alpine
    develop: {watch: [{action: sync, path: ~/linked, target: /work}]}
""")
    cmd = [binary, "compose", "-p", "demo", "-f", "linked.yml"]
    rendered = subprocess.check_output([*cmd, "config"], cwd=home, env=env)
    assert str(src).encode() in rendered, rendered
    rejected = subprocess.run([*cmd, "watch", "--no-up"], cwd=home, env=env,
                              capture_output=True, timeout=5)
    assert rejected.returncode == 1 and not select.select([listener], [], [], 0)[0], rejected
    with subprocess.Popen([binary, "compose", "-p", "demo", "watch", "--no-up"],
                          cwd=home, env=env, stdout=subprocess.PIPE) as proc:
        try:
            reply_snapshot(listener)
            assert upload(listener) == {"work/nested/data": b"hello", "work/nested": None}
            read_until(proc.stdout.fileno(), b"Watch enabled")
            (src / "nested/.edit.swp").write_text("skip")
            assert not select.select([listener], [], [], 0.4)[0]
            (src / "Dockerfile").write_text("edited")
            reply_snapshot(listener)
            assert upload(listener) == {"work/Dockerfile": b"edited"}
            read_until(proc.stdout.fileno(), b"sync web")
            source = home / "large"
            with source.open("wb") as f:
                f.seek(17 << 20)
                f.write(b"tail")
            source.chmod(0o751)
            os.utime(source, (1700000000, 1700000000))
            source.rename(src / "large")
            reply_snapshot(listener)
            stream(listener, (17 << 20) + 4)
            read_until(proc.stdout.fileno(), b"sync web")
            proc.send_signal(signal.SIGINT)
            assert proc.wait(timeout=8) == 0
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, socket.socket(socket.AF_UNIX) as sock:
        sock.bind(f"{tmp}/sock")
        sock.listen()
        sock.settimeout(8)
        exercise(Path(sys.argv[1]).resolve(), Path(tmp), sock)
    print("Compose Watch aliases, filters, metadata and large-file streaming passed")
