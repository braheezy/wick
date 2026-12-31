"""Exercise Compose up menu input, terminal restoration and watch on a disposable socket."""
import argparse
import base64
import json
import os
from pathlib import Path
import pty
import select
import signal
import socket
import subprocess
import tempfile
import termios
import time

from compose_abort_on_exit_test import die, stop_reply
from progress_test import log_frame, respond, resize


IDENTITY = "a" * 64
IMAGE = "alpine:3.22"
MENU = b"w Enable Watch   d Detach"


def snapshot():
    return dict(capacity=32, containers=[dict(
        id=IDENTITY, name="demo-web-1", state="running", digest="sha256:" + "e" * 64,
        owner=dict(project="demo", service="web", number=1, hash="c" * 64),
        private=False, published=False, bound=False)],
        images=[dict(name=IMAGE, digest="sha256:" + "e" * 64)],
        volumes=False, publish=False, export_path=None, writable=False)


def reply_snapshot(listener):
    with respond(listener, b"/wick/compose/v1") as conn:
        conn.sendall(json.dumps(snapshot()).encode())


def read_until(fd, marker, output=b"", timeout=8):
    deadline = time.monotonic() + timeout
    while marker not in output and time.monotonic() < deadline:
        if select.select([fd], [], [], 0.2)[0]:
            output += os.read(fd, 8192)
    assert marker in output, output
    return output


def request(listener, method, route):
    conn, _ = listener.accept()
    conn.settimeout(5)
    with conn.makefile("rb") as reader:
        line = reader.readline().decode().rstrip()
        headers = {}
        while (header := reader.readline()) != b"\r\n":
            assert header, line
            key, value = header.decode().split(":", 1)
            headers[key.lower()] = value.strip()
        body = reader.read(int(headers.get("content-length", 0)))
    assert line.startswith(f"{method} {route}"), line
    return conn, body


def reply(conn, status, data=b""):
    with conn:
        conn.sendall(f"HTTP/1.1 {status}\r\nConnection: close\r\n"
                     f"Content-Length: {len(data)}\r\n\r\n".encode() + data)


def restart_reply(listener):
    with listener.accept()[0] as conn:
        conn.settimeout(3)
        data = b""
        while b"\r\n\r\n" not in data:
            data += conn.recv(4096)
        assert data.startswith(f"POST /v1.52/containers/{IDENTITY}/restart?t=".encode()), data
        conn.sendall(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")


def attached(binary, home, listener, flags, environment, enabled, action):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], TERM="xterm-256color",
               DOCKER_HOST=f"unix://{home}/sock", **environment)
    command = [binary, "compose", "-p", "demo", "up", "--no-recreate", *flags]
    master, slave = pty.openpty()
    resize(slave, 90)
    original = termios.tcgetattr(slave)
    try:
        with subprocess.Popen(command, cwd=home, env=env, stdin=slave, stdout=slave,
                              stderr=slave) as proc:
            try:
                reply_snapshot(listener)
                if not any(flag in flags for flag in ("--progress=plain", "--progress=quiet")):
                    with respond(listener, b"/wick/compose/v1?resources=1") as conn:
                        conn.sendall(b"[]")
                with respond(listener, f"/containers/{IDENTITY}/logs?".encode()) as logs:
                    logs.sendall(log_frame(1, b"ready-menu\n"))
                    marker = (base64.b64encode(b"ready-menu\n")
                              if "--progress=json" in flags else b"ready-menu")
                    output = read_until(master, marker)
                    if enabled:
                        assert MENU in output, output
                        assert termios.tcgetattr(slave) != original
                        if action == "watch":
                            os.write(master, b"w")
                            reply_snapshot(listener)
                            read_until(master, b"w Disable Watch")
                            (home / "watched.txt").write_text("changed\n")
                            reply_snapshot(listener)
                            restart_reply(listener)
                            read_until(master, b"restart web")
                            os.write(master, b"w")
                            read_until(master, b"Watch disabled")
                            (home / "watched.txt").write_text("ignored\n")
                            assert not select.select([listener], [], [], 0.3)[0]
                            os.write(master, b"d")
                        elif action == "interrupt":
                            proc.send_signal(signal.SIGINT)
                            stop_reply(listener, IDENTITY, "204 No Content")
                        elif action == "detach":
                            os.write(master, b"d")
                        else:
                            logs.close()
                    else:
                        assert MENU not in output, output
                        assert termios.tcgetattr(slave) == original, (termios.tcgetattr(slave), original)
                        os.write(master, b"d")
                        assert proc.poll() is None
                        logs.close()
                    assert proc.wait(timeout=8) == 0
                    assert termios.tcgetattr(slave) == original, (termios.tcgetattr(slave), original)
                    assert not select.select([listener], [], [], 0.15)[0]
            except Exception:
                while select.select([master], [], [], 0)[0]:
                    print(os.read(master, 8192))
                raise
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
    finally:
        os.close(master)
        os.close(slave)


def watching(binary, home, listener, flag):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], TERM="xterm-256color",
               DOCKER_HOST=f"unix://{home}/sock")
    command = [binary, "compose", "-p", "demo", "up", flag, "--menu"]
    master, slave = pty.openpty()
    resize(slave, 90)
    original = termios.tcgetattr(slave)
    try:
        with subprocess.Popen(command, cwd=home, env=env, stdin=slave, stdout=slave,
                              stderr=slave) as proc:
            try:
                with respond(listener, b"/wick/compose/v1?images=") as conn:
                    conn.sendall(json.dumps(dict(snapshot(), containers=[])).encode())
                conn, body = request(listener, "POST", "/v1.52/containers/create?name=demo-web-1")
                assert json.loads(body)["WickCompose"]["service"] == "web"
                reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
                conn, _ = request(listener, "POST", f"/v1.52/containers/{IDENTITY}/start")
                reply(conn, "204 No Content")
                reply_snapshot(listener)
                with respond(listener, f"/containers/{IDENTITY}/logs?".encode()) as logs:
                    logs.sendall(log_frame(1, b"watch-started\n"))
                    assert b"w Disable Watch" in read_until(master, b"watch-started")
                    os.write(master, b"w")
                    read_until(master, b"Watch disabled")
                    logs.sendall(log_frame(1, b"watch-paused\n"))
                    read_until(master, b"watch-paused")
                    os.write(master, b"w")
                    reply_snapshot(listener)
                    read_until(master, b"w Disable Watch")
                    os.write(master, b"d")
                    assert proc.wait(timeout=8) == 0
                assert termios.tcgetattr(slave) == original
                assert not select.select([listener], [], [], 0.15)[0]
            except Exception:
                while select.select([master], [], [], 0)[0]:
                    print(os.read(master, 8192))
                raise
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
    finally:
        os.close(master)
        os.close(slave)


def redirected_watch(binary, home, listener, hidden):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    flags = ["--no-attach", "web", "--exit-code-from", "web"] if hidden else ["--attach", "web", "--no-recreate"]
    command = [binary, "compose", "-p", "demo", "up", "--watch", "--menu=false", *flags]
    with subprocess.Popen(command, cwd=home, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        try:
            if not hidden:
                reply_snapshot(listener)
            else:
                with respond(listener, b"/wick/compose/v1?images=") as conn:
                    conn.sendall(json.dumps(dict(snapshot(), containers=[])).encode())
                conn, _ = request(listener, "POST", "/v1.52/containers/create?name=demo-web-1")
                reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
                conn, _ = request(listener, "POST", f"/v1.52/containers/{IDENTITY}/start")
                reply(conn, "204 No Content")
            reply_snapshot(listener)
            with respond(listener, f"/containers/{IDENTITY}/logs?".encode()) as logs:
                logs.sendall(log_frame(1, b"watch-output\n"))
                if hidden:
                    with respond(listener, b"/events?") as events:
                        events.sendall(die(IDENTITY, 7))
                        stop_reply(listener, IDENTITY, "304 Not Modified")
                else:
                    read_until(proc.stdout.fileno(), b"watch-output")
                    (home / "watched.txt").write_text("redirected change\n")
                    reply_snapshot(listener)
                    restart_reply(listener)
                    read_until(proc.stdout.fileno(), b"restart web")
                    proc.send_signal(signal.SIGINT)
                    stop_reply(listener, IDENTITY, "204 No Content")
            output, _ = proc.communicate(timeout=8)
            assert proc.returncode == (7 if hidden else 0), output
            assert b"watch-output" not in output and MENU not in output, output
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def standalone_watch(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    command = [binary, "compose", "-p", "demo", "watch", "--no-up"]
    with subprocess.Popen(command, cwd=home, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        try:
            reply_snapshot(listener)
            read_until(proc.stdout.fileno(), b"Watch enabled")
            (home / "watched.txt").write_text("standalone change\n")
            reply_snapshot(listener)
            restart_reply(listener)
            read_until(proc.stdout.fileno(), b"restart web")
            proc.send_signal(signal.SIGTERM)
            assert proc.wait(timeout=8) == 0
            assert not select.select([listener], [], [], 0.15)[0]
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def noninteractive_modes(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], TERM="xterm-256color",
               DOCKER_HOST=f"unix://{home}/sock")
    command = [binary, "compose", "-p", "demo", "up", "--no-recreate", "--menu"]
    for mode in ("-d", "--detach", "--wait", "--dry-run"):
        master, slave = pty.openpty()
        resize(slave, 90)
        original = termios.tcgetattr(slave)
        try:
            with subprocess.Popen(command + [mode], cwd=home, env=env, stdin=slave,
                                  stdout=slave, stderr=slave) as proc:
                try:
                    reply_snapshot(listener)
                    if mode == "--wait":
                        conn, _ = request(listener, "POST", f"/v1.52/containers/{IDENTITY}/wick-ready")
                        reply(conn, "204 No Content")
                    if mode != "--dry-run":
                        with respond(listener, b"/wick/compose/v1?resources=1") as conn:
                            conn.sendall(b"[]")
                    assert proc.wait(timeout=8) == 0
                    output = b""
                    while select.select([master], [], [], 0)[0]:
                        output += os.read(master, 8192)
                    assert MENU not in output, output
                    assert termios.tcgetattr(slave) == original
                    assert not select.select([listener], [], [], 0.15)[0]
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
        finally:
            os.close(master)
            os.close(slave)


def exercise(binary, home):
    (home / "compose.yaml").write_text(f"""services:
  web:
    image: {IMAGE}
    command: [sleep, '300']
    develop:
      watch:
        - path: ./watched.txt
          action: restart
""")
    (home / "watched.txt").write_text("original\n")
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(home / "sock"))
        listener.listen()
        listener.settimeout(8)
        for flags, env, enabled, action in (
            (["--menu"], {}, True, "detach"),
            ([], {}, True, "interrupt"),
            (["--menu=true"], {"COMPOSE_MENU": "false"}, True, "watch"),
            (["--menu=false"], {"COMPOSE_MENU": "true"}, False, "eof"),
            ([], {"COMPOSE_MENU": "false"}, False, "eof"),
            ([], {"COMPOSE_MENU": " Y "}, True, "eof"),
            (["--menu", "--progress=plain"], {}, False, "eof"),
            (["--menu", "--progress=quiet"], {}, True, "detach"),
            (["--menu", "--progress=json"], {}, False, "eof"),
            (["--menu", "--log-filter"], {}, False, "eof"),
            (["--menu=false", "--menu"], {}, True, "detach"),
            (["--menu", "--menu=false"], {}, False, "eof"),
        ):
            attached(binary, home, listener, flags, env, enabled, action)
        noninteractive_modes(binary, home, listener)
        for flag in ("--watch", "-w"):
            watching(binary, home, listener, flag)
        for hidden in (False, True):
            redirected_watch(binary, home, listener, hidden)
        standalone_watch(binary, home, listener)
        (home / ".env").write_text("COMPOSE_MENU=false\n")
        attached(binary, home, listener, [], {}, False, "eof")
        # A redirected invocation must never consume stdin or print menu text.
        env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
        command = [binary, "compose", "-p", "demo", "up", "--no-recreate", "--menu"]
        with subprocess.Popen(command, cwd=home, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            reply_snapshot(listener)
            with respond(listener, f"/containers/{IDENTITY}/logs?".encode()) as logs:
                logs.sendall(log_frame(1, b"redirected\n"))
            output, errors = proc.communicate(b"d", timeout=8)
            assert proc.returncode == 0 and b"redirected" in output, (output, errors)
            assert MENU not in output
        with subprocess.Popen(command + ["-d"], cwd=home, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            reply_snapshot(listener)
            output, errors = proc.communicate(timeout=8)
            assert proc.returncode == 0 and MENU not in output, (output, errors)
        assert not select.select([listener], [], [], 0.15)[0]
        for flags in (["up", "--menu=invalid"], ["watch", "--menu"],
                      ["logs", "--menu"], ["plan", "--menu"]):
            proc = subprocess.run([binary, "compose", *flags], cwd=home, env=env,
                                  capture_output=True, timeout=5)
            assert proc.returncode != 0 and not select.select([listener], [], [], 0)[0], proc


def runtime(binary, home):
    """A signed runtime verifies watch replacement, renewed logs and teardown."""
    root = home / "project"
    root.mkdir()
    env = dict(HOME=str(home), PATH=os.environ["PATH"], TERM="xterm-256color")
    version = root / "version"
    version.write_text("initial-menu-version\n")
    (root / "Dockerfile").write_text(f"FROM {IMAGE}\nCOPY version /version\n")
    (root / "compose.yaml").write_text("""name: menutrial
services:
  web:
    image: menu-watch:dev
    build: .
    command: [sh, -ec, 'cat /version; exec sleep 300']
    stop_grace_period: 1s
    develop:
      watch:
        - path: ./version
          action: rebuild
""")

    def cli(*args):
        result = subprocess.run([binary, *args], env=env, cwd=root, capture_output=True,
                                text=True, timeout=300)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    def attached_run(action, expected_id):
        master, slave = pty.openpty()
        resize(slave, 90)
        original = termios.tcgetattr(slave)
        try:
            with subprocess.Popen([binary, "compose", "up", "--menu"], env=env, cwd=root,
                                  stdin=slave, stdout=slave, stderr=slave) as proc:
                try:
                    read_until(master, MENU, timeout=120)
                    assert cli("compose", "ps", "-q") == expected_id
                    if action == "rebuild":
                        os.write(master, b"w")
                        read_until(master, b"w Disable Watch", timeout=30)
                        version.write_text("replacement-menu-version\n")
                        read_until(master, b"replacement-menu-version", timeout=180)
                        replacement = cli("compose", "ps", "-q")
                        assert replacement and replacement != expected_id
                        assert cli("compose", "exec", "-T", "web", "cat", "/version") == "replacement-menu-version"
                        os.write(master, b"d")
                        assert proc.wait(timeout=15) == 0
                        assert cli("compose", "ps", "-q") == replacement
                        return replacement
                    proc.send_signal(signal.SIGINT)
                    assert proc.wait(timeout=15) == 0
                    assert not cli("compose", "ps", "-q")
                    assert cli("compose", "ps", "-a", "-q") == expected_id
                    return expected_id
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
                    assert termios.tcgetattr(slave) == original
        finally:
            os.close(master)
            os.close(slave)

    try:
        cli("compose", "up", "-d", "--build")
        initial = cli("compose", "ps", "-q")
        assert initial
        replacement = attached_run("rebuild", initial)
        attached_run("interrupt", replacement)
        cli("compose", "down")
        assert not cli("compose", "ps", "-a", "-q")
    finally:
        cli("engine", "stop")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--runtime", action="store_true")
    options = parser.parse_args()
    binary = str(options.binary.resolve())
    with tempfile.TemporaryDirectory(prefix="wick-menu-", dir="/private/tmp") as directory:
        if options.runtime:
            runtime(binary, Path(directory))
        else:
            exercise(binary, Path(directory))
    print("Compose menu runtime passed" if options.runtime else
          "Compose menu terminal, detach, watch and redirected modes passed")
