"""Exercise Wick's CLI with ImageCreate and ContainerLogs streams and no guest VM."""
import base64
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


def respond(listener, route, requests=None):
    conn, _ = listener.accept()
    conn.settimeout(3)
    data = b""
    while b"\r\n\r\n" not in data:
        packet = conn.recv(4096)
        assert packet and len(data) < 8192
        data += packet
    if requests is not None:
        requests.append(data.split()[1])
    assert route in data and b"X-Wick-Pull: digest" not in data
    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n")
    return conn


def exercise(binary, cwd, listener, mode, color=False, fail=False, aggregate=False, from_env=False):
    command = [binary, "compose", "pull"]
    env = dict(HOME=str(cwd), TERM="xterm-256color", DOCKER_HOST=f"unix://{cwd}/sock")
    if not color:
        env["NO_COLOR"] = "1"
    if from_env:
        env["COMPOSE_PROGRESS"] = mode
    elif mode:
        env["COMPOSE_PROGRESS"] = "invalid"
        command += ["--progress", mode]
    master, slave = pty.openpty()
    resize(slave, 110 if aggregate else 90)
    output = slave if mode in (None, "auto") else subprocess.PIPE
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
                        assert b"2/4 layers" in before and b"1 cached" in before, before
                        assert "25% [·▄··]".encode() in before, before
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
            if mode == "tty":
                assert b"\x1b[" in data and b"alpine" in data, data
            if mode in ("quiet", "none"):
                assert data == b"", data
            if mode == "plain":
                assert data == b"Pulled alpine\n", data
        finally:
            if proc.poll() is None:
                proc.kill()
            os.close(master)


def log_frame(fd, payload):
    return struct.pack(">B3xI", fd, len(payload)) + payload


def exercise_logs(binary, cwd, listener, flags=(), mode="auto", tty=1, global_flags=()):
    env = dict(HOME=str(cwd), TERM="xterm-256color", DOCKER_HOST=f"unix://{cwd}/sock")
    command = [binary, "compose", "-p", "demo", "--progress", mode, *global_flags, "logs", *flags]
    containers = []
    for i, (name, number) in enumerate([("db", 1), ("web", 12)]):
        owner = dict(project="demo", service=name, number=number, hash="c"*64)
        containers.append(dict(id="ab"[i]*64, name=f"demo-{name}-{number}", owner=owner,
                               state="running", digest=None, private=False, published=False, bound=False))
    master, slave = pty.openpty()
    streams = [slave if tty == fd else subprocess.PIPE for fd in (1, 2)]
    try:
        with subprocess.Popen(command, cwd=cwd, env=env, stdout=streams[0], stderr=streams[1]) as proc:
            try:
                with respond(listener, b"/wick/compose/v1") as conn:
                    conn.sendall(json.dumps(dict(containers=containers, images=[], volumes=False,
                                                 publish=False, export_path=None, writable=False)).encode())
                for record in containers:
                    requests = []
                    with respond(listener, b"/containers/" + record["id"].encode() + b"/logs?", requests) as conn:
                        assert (b"follow=true" in requests[0]) == ("-f" in flags)
                        conn.sendall(log_frame(1, b"he") + log_frame(2, b"warn\n") +
                                     log_frame(1, b"llo\nagain\n"))
                result = list(proc.communicate(timeout=5))
                assert proc.returncode == 0, result
            finally:
                if proc.poll() is None:
                    proc.kill()
        if tty:
            data = b""
            while select.select([master], [], [], 0)[0]:
                data += os.read(master, 4096)
            result[tty - 1] = data.replace(b"\r\n", b"\n")
    finally:
        os.close(master)
        os.close(slave)
    if mode == "json":
        assert not result[1]
        rows = [json.loads(line) for line in result[0].splitlines()]
        for service, replica in [("db", 1), ("web", 12)]:
            for action, expected in [("stdout", b"hello\nagain\n"), ("stderr", b"warn\n")]:
                assert b"".join(base64.b64decode(r["detail"]) for r in rows
                                if (r["name"], r["replica"], r["action"]) == (service, replica, action)) == expected
        return
    for fd, data in enumerate(result, 1):
        aligned = tty == fd and mode == "auto" and "--no-log-prefix" not in flags
        ansi = rb"\x1b\[[0-9;]+m"
        assert bool(re.search(ansi, data)) == (aligned and "--no-color" not in flags), data
        expected = []
        for label in ("db-1", "web-12"):
            prefix = f"{label:<6} │ " if aligned else f"{label} | "
            if "--no-log-prefix" in flags:
                prefix = ""
            expected.extend(prefix + line for line in (["hello", "again"] if fd == 1 else ["warn"]))
        assert sorted(re.sub(ansi, b"", data).decode().splitlines()) == sorted(expected), data


def exercise_pulls(binary, cwd, listener, action, width, targeted=False, failure=None, env_limit=False):
    (cwd / "compose.yaml").write_text(
        "services:\n  db: {image: alpine}\n  cache: {image: busybox}\n"
        "  web: {image: redis, depends_on: [db, cache]}\n")
    command = [binary, "compose", "-p", "trial", "--progress", "json"]
    if width == 2 and not env_limit:
        command += ["--parallel", "2"]
    command += ["up", "-d"] if action == "up" else ["pull"]
    if failure == "ignore":
        command.append("--ignore-pull-failures")
    if targeted:
        if action == "pull":
            command.append("--include-deps")
        command.append("web")
    env = dict(HOME=str(cwd), TERM="dumb", DOCKER_HOST=f"unix://{cwd}/sock")
    if env_limit:
        env["COMPOSE_PARALLEL_LIMIT"] = str(width)
    requests = []

    def finish(conn, fail=False):
        with conn:
            event = dict(error="test failure") if fail else dict(status="Digest: sha256:" + "a"*64)
            conn.sendall(json.dumps(event).encode() + b"\n")

    with subprocess.Popen(command, env=env, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        pending = []
        try:
            with respond(listener, b"/wick/compose/v1?images=", requests) as conn:
                names = requests.pop().split(b"images=")[1].decode().split(",")
                assert sorted(names) == ["alpine", "busybox", "redis"], names
                conn.sendall(json.dumps(dict(containers=[], capacity=8, parallelism=1,
                    images=[dict(name=name, digest=None) for name in names],
                    volumes=False, publish=False, export_path=None, writable=False)).encode())
            expected = 2 if failure == "stop" else 3
            for _ in range(expected):
                if len(pending) == width:
                    assert not select.select([listener], [], [], 0.1)[0], command
                    finish(pending.pop(), failure == "ignore")
                pending.append(respond(listener, b"/images/create?", requests))
            assert len(set(requests)) == expected, requests
            # Fail up before it can mutate containers. Outstanding pulls must drain.
            failed = action == "up" or failure == "stop"
            finish(pending.pop(), failed)
            if pending:
                assert not select.select([listener], [], [], 0.1)[0]
                assert proc.poll() is None
            while pending:
                finish(pending.pop())
            output = proc.communicate(timeout=5)
            assert (proc.returncode > 0 if failed else proc.returncode == 0), output
        except BaseException:
            for conn in pending:
                conn.close()
            if proc.poll() is None:
                proc.kill()
            print(command, proc.communicate())
            raise


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as server:
        home = Path(directory)
        server.bind(str(home / "sock"))
        server.settimeout(5)
        server.listen()
        binary_path = Path(sys.argv[1]).resolve()
        exercise_pulls(binary_path, home, server, "pull", 2, failure="ignore")
        for action in ("pull", "up"):
            exercise_pulls(binary_path, home, server, action, 2, failure="stop")
            exercise_pulls(binary_path, home, server, action, 3)
            exercise_pulls(binary_path, home, server, action, 2)
            exercise_pulls(binary_path, home, server, action, 2, env_limit=True)
            exercise_pulls(binary_path, home, server, action, 1, targeted=True)
        (home / "compose.yaml").write_text("services: {db: {image: alpine}}\n")
        for progress in ("plain", "quiet", "json", None):
            exercise(binary_path, home, server, progress)
        for progress in ("tty", "none", "json", "plain"):
            exercise(binary_path, home, server, progress, from_env=True)
        exercise(binary_path, home, server, "tty")
        exercise(binary_path, home, server, "none")
        exercise(binary_path, home, server, "json", fail=True)
        exercise(binary_path, home, server, None, color=True)
        for progress in (None, "auto", "json"):
            exercise(binary_path, home, server, progress, aggregate=True)
        (home / "compose.yaml").write_text("services: {db: {image: alpine}, web: {image: alpine}}\n")
        exercise_logs(binary_path, home, server)
        exercise_logs(binary_path, home, server, tty=2)
        exercise_logs(binary_path, home, server, flags=["--dry-run", "-f"], tty=0)
        exercise_logs(binary_path, home, server, global_flags=["--dry-run"], tty=0)
        exercise_logs(binary_path, home, server, flags=["--no-color"])
        exercise_logs(binary_path, home, server, flags=["--no-log-prefix"])
        exercise_logs(binary_path, home, server, mode="plain")
        exercise_logs(binary_path, home, server, mode="json", tty=0)
    print("Compose parallel pulls, logs, progress streaming, resize, color, plain, quiet, JSON and late errors passed")
