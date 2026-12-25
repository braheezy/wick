"""Exercise Wick's CLI with a slow ImageCreate stream and no guest VM."""
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import termios


def resize(fd, columns):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 12, columns, 0, 0))


def respond(listener, route):
    conn, _ = listener.accept()
    conn.settimeout(3)
    data = b""
    while b"\r\n\r\n" not in data:
        packet = conn.recv(4096)
        assert packet and len(data) < 8192
        data += packet
    assert route in data and b"X-Wick-Pull: digest" not in data
    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n")
    return conn


def exercise(binary, cwd, listener, mode, color=False, fail=False, aggregate=False):
    command = [binary, "compose", "pull"]
    env = dict(HOME=str(cwd), TERM="xterm-256color", DOCKER_HOST=f"unix://{cwd}/sock")
    if not color:
        env["NO_COLOR"] = "1"
    if mode:
        command += ["--progress", mode]
    master, slave = pty.openpty()
    resize(slave, 90)
    output = slave if mode in (None, "layers") else subprocess.PIPE
    with subprocess.Popen(command, env=env, cwd=cwd, stdout=output, stderr=subprocess.PIPE) as proc:
        os.close(slave)
        try:
            with respond(listener, b"/wick/compose/v1?images=") as conn:
                conn.sendall(json.dumps(dict(containers=[], images=[dict(name="alpine", digest=None)],
                                             volumes=False, publish=False, export_path=None,
                                             writable=False)).encode())
            before = b""
            with respond(listener, b"/images/create?") as conn:
                message = dict(status="Downloading", id="123456789abc",
                               progressDetail=dict(current=524288, total=1048576))
                if aggregate:
                    message["wickTransfer"] = dict(layer=2, layers=4, cached=1,
                                                   downloaded=524288, total=2097152)
                packet = json.dumps(message).encode()
                conn.sendall(packet[:15])
                conn.sendall(packet[15:] + b"\n")
                if output == slave:
                    for _ in range(12):
                        assert select.select([master], [], [], 2)[0]
                        before += os.read(master, 8192)
                        if (b"ETA " if aggregate else b"50%") in before:
                            break
                    if aggregate:
                        assert b"25%" in before and b"1.5 MiB left" in before, before
                        assert b"/s" in before and b"ETA " in before, before
                        assert (b"Layer 2/4" in before) == (mode == "layers"), before
                        if mode == "layers":
                            assert b"1 cached" in before, before
                    else:
                        assert b"50%" in before and b"Layer 1" in before, before
                    assert bool(re.search(rb"\x1b\[[0-9;]+m", before)) == color
                    resize(master, 32)
                    assert select.select([master], [], [], 2)[0]
                    os.read(master, 8192)
                last = dict(error="later failure") if fail else dict(status="Digest: sha256:" + "a"*64)
                conn.sendall(json.dumps(last).encode() + b"\n")
            data, err = proc.communicate(timeout=6)
            assert (proc.returncode != 0) == fail, err
            if mode == "json":
                rows = [json.loads(line) for line in data.splitlines()]
                assert rows[1]["current"] == 524288
                if aggregate:
                    assert rows[1]["transfer"] == message["wickTransfer"]
                    assert rows[1]["estimate"]["remaining"] == 1572864
                assert rows[-1]["phase"] == ("failed" if fail else "completed")
            if mode == "quiet":
                assert data == b"", data
            if mode == "plain":
                assert data == b"Pulled alpine\n", data
        finally:
            if proc.poll() is None:
                proc.kill()
            os.close(master)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as server:
        home = Path(directory)
        (home / "compose.yaml").write_text("services: {db: {image: alpine}}\n")
        server.bind(str(home / "sock"))
        server.settimeout(5)
        server.listen()
        binary_path = Path(sys.argv[1]).resolve()
        for progress in ("plain", "quiet", "json", None):
            exercise(binary_path, home, server, progress)
        exercise(binary_path, home, server, "json", fail=True)
        exercise(binary_path, home, server, None, color=True)
        for progress in (None, "layers", "json"):
            exercise(binary_path, home, server, progress, aggregate=True)
    print("Progress streaming, resize, color, plain, quiet, JSON and late errors passed")
