"""Verify Compose exec dry-run and interactive input against a disposable Engine API socket."""
import http.server
import json
import os
import pty
import select
import socket
import socketserver
import subprocess
import sys
import tempfile
import termios
import threading
from pathlib import Path


SNAPSHOT = "/v1.52/wick/compose/v1"
EXEC_ID = "e" * 64


class Engine(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def reply(self, status, value=None):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.server.requests.append(("GET", self.path))
        if self.path == f"/v1.52/exec/{EXEC_ID}/json":
            self.reply(200, {"Running": False, "ExitCode": 23})
        else:
            self.reply(200, self.server.snapshot)

    def do_POST(self):
        self.server.requests.append(("POST", self.path))
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == f"/v1.52/containers/{'b' * 64}/exec":
            self.server.command = body["Cmd"]
            self.server.config = body
            self.reply(201, {"Id": EXEC_ID})
        elif self.path == f"/v1.52/exec/{EXEC_ID}/start":
            if body.get("Detach"):
                self.reply(200)
            else:
                self.send_response(101)
                self.send_header("Connection", "Upgrade")
                self.send_header("Upgrade", "tcp")
                self.end_headers()
                self.connection.settimeout(0.2 if not self.server.config["AttachStdin"] else 3)
                self.server.input = b""
                try:
                    while len(self.server.input) < 1024:
                        data = self.connection.recv(1024)
                        if not data:
                            break
                        self.server.input += data
                except socket.timeout:
                    pass
                assert body.get("Tty", False) == self.server.config["Tty"]
                if body.get("Tty"):
                    self.wfile.write(b"ok\n")
                else:
                    self.wfile.write(b"\x01\0\0\0\0\0\0\x03ok\n"
                                     b"\x02\0\0\0\0\0\0\x04err\n")
                self.close_connection = True
        else:
            self.reply(400)


def exercise(wick, root, server):
    containers = []
    for number, state, identity in ((1, "running", "a"), (2, "running", "b"),
                                    (3, "exited", "c")):
        containers.append(dict(id=identity * 64, name=f"demo-app-{number}", state=state,
                               owner=dict(project="demo", service="app", number=number,
                                          hash="d" * 64), digest=None, private=False,
                               published=False, bound=False))
    server.snapshot = dict(capacity=32, containers=containers, images=[], volumes=False,
                           publish=False, export_path=None, writable=False)
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")

    def run(args, status, requests, message=""):
        server.requests = []
        result = subprocess.run([wick, "compose", "-p", "demo", *args], cwd=root,
                                env=env, capture_output=True, text=True, timeout=5)
        assert result.returncode == status and not result.stdout, (args, result)
        if status:
            assert result.stderr and message in result.stderr, (args, result)
        else:
            assert not result.stderr, (args, result)
        assert server.requests == requests, (args, server.requests)

    read = [("GET", SNAPSHOT)]
    for flags in (["--dry-run", "exec"], ["exec", "--dry-run"],
                  ["exec", "--dry-run=true"], ["--dry-run=false", "exec", "--dry-run"]):
        run([*flags, "-d", "--index", "2", "app", "touch", "/marker"], 0, read)
        run([*flags, "-T", "app", "true"], 1, read, "interactive exec in dry-run mode")
        for index in ("3", "4"):
            run([*flags, "-d", "--index", index, "app", "true"], 1, read,
                "service not running")

    writes = read + [("POST", f"/v1.52/containers/{'b' * 64}/exec"),
                     ("POST", f"/v1.52/exec/{EXEC_ID}/start")]
    for flags in (["exec"], ["exec", "--dry-run=false"], ["--dry-run=false", "exec"],
                  ["--dry-run", "exec", "--dry-run=false"],
                  ["exec", "--dry-run", "--dry-run=false"]):
        run([*flags, "-d", "--index", "2", "app", "echo", "--dry-run"], 0, writes)
        assert server.command == ["echo", "--dry-run"]
    # The last boolean wins, while the guest arguments remain untouched.
    attached = writes + [("GET", f"/v1.52/exec/{EXEC_ID}/json")]
    for flags, interactive in (([], True), (["--interactive"], True),
                               (["--interactive=true"], True), (["-i"], True),
                               (["--interactive=false"], False), (["-i=false"], False),
                               (["-i=false", "-i"], True),
                               (["-i", "--interactive=false"], False)):
        server.requests = []
        result = subprocess.run([wick, "compose", "-p", "demo", "exec", "-T", *flags,
                                 "--index", "2", "app", "echo", "--interactive=false"],
                                cwd=root, env=env, capture_output=True, input=b"input\n", timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (23, b"ok\n", b"err\n"), result
        assert server.requests == attached, (flags, server.requests)
        assert server.config["AttachStdin"] is interactive, (flags, server.config)
        assert server.input == (b"input\n" if interactive else b""), (flags, server.input)
        assert server.config["AttachStdout"] and server.config["AttachStderr"]
        assert not server.config["Tty"]
        assert server.command == ["echo", "--interactive=false"]

    for flags, privileged in (([], False), (["--privileged"], True),
                              (["--privileged=true"], True), (["--privileged=false"], False),
                              (["--privileged", "--privileged=false"], False),
                              (["--privileged=false", "--privileged"], True)):
        run(["exec", "-d", *flags, "--index", "2", "app", "echo", "--privileged"], 0, writes)
        assert server.config["Privileged"] is privileged
        assert server.command == ["echo", "--privileged"]
    server.requests = []
    result = subprocess.run([wick, "compose", "-p", "demo", "exec", "-T", "--privileged",
                             "--interactive=false", "--index", "2", "app", "true"],
                            cwd=root, env=env, capture_output=True, input=b"", timeout=5)
    assert (result.returncode, result.stdout, result.stderr) == (23, b"ok\n", b"err\n")
    assert server.requests == attached and server.config["Privileged"]
    run(["exec", "--dry-run", "-d", "--privileged", "app", "true"], 0, read)
    run(["exec", "--privileged=invalid", "app", "true"], 1, [])

    # Disabling input must keep terminal output and avoid changing host termios.
    master, slave = pty.openpty()
    try:
        saved = termios.tcgetattr(slave)
        server.requests = []
        result = subprocess.run([wick, "compose", "-p", "demo", "exec", "-i=false",
                                 "--privileged", "--index", "2", "app", "true"], cwd=root, env=env,
                                stdin=slave, stdout=slave, stderr=subprocess.PIPE, timeout=5)
        assert (result.returncode, result.stderr) == (23, b""), result
        assert select.select([master], [], [], 1)[0]
        assert os.read(master, 1024) == b"ok\r\n"
        assert termios.tcgetattr(slave) == saved
        assert server.requests == attached
        assert server.config["Tty"] and not server.config["AttachStdin"]
        assert server.config["Privileged"]
    finally:
        os.close(master)
        os.close(slave)

    # Compose 5.8.1 accepts the hidden tty flag but only no-tty controls TTY.
    # Exercise the same spellings with redirected streams and a host terminal.
    for flags in (["--tty"], ["-t"], ["--tty=true"], ["--tty=false"],
                  ["-t=false"], ["-t=false", "--tty"], ["--tty", "-t=false"],
                  ["-T", "--tty"], ["--tty", "-T"]):
        command = [wick, "compose", "-p", "demo", "exec", *flags,
                   "-i=false", "--index", "2", "app", "echo", "--tty=false"]
        server.requests = []
        result = subprocess.run(command, cwd=root, env=env, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (23, b"ok\n", b"err\n")
        assert server.requests == attached and not server.config["Tty"]
        assert server.command == ["echo", "--tty=false"]

        master, slave = pty.openpty()
        try:
            saved = termios.tcgetattr(slave)
            server.requests = []
            result = subprocess.run(command, cwd=root, env=env, stdin=slave, stdout=slave,
                                    stderr=subprocess.PIPE, timeout=5)
            tty = "-T" not in flags
            assert (result.returncode, result.stderr) == (23, b"" if tty else b"err\n")
            assert select.select([master], [], [], 1)[0]
            assert os.read(master, 1024) == b"ok\r\n"
            assert termios.tcgetattr(slave) == saved
            assert server.requests == attached and server.config["Tty"] is tty
            assert not server.config["AttachStdin"]
        finally:
            os.close(master)
            os.close(slave)

    for flags in (["-T=false"], ["--no-TTY=false"], ["--no-tty", "-T=false"]):
        result = subprocess.run([wick, "compose", "-p", "demo", "exec", *flags,
                                 "-i=false", "--index", "2", "app", "true"],
                                cwd=root, env=env, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (23, b"ok\n", b"")
        assert server.config["Tty"] and not server.config["AttachStdin"]
    for flag in ("--tty", "--tty=false", "-t=false"):
        run(["exec", "-d", flag, "--index", "2", "app", "true"], 0, writes)
        assert not server.config["Tty"]
    run(["exec", "--tty=invalid", "app", "true"], 1, [])
    run(["exec", "-t=invalid", "app", "true"], 1, [])

    for flag in ("--interactive=true", "--interactive=false"):
        run(["exec", "-d", flag, "--index", "2", "app", "true"], 0, writes)
        assert not any(server.config[key] for key in ("AttachStdin", "AttachStdout", "AttachStderr"))

    for args in (["exec", "--dry-run=invalid", "app", "true"],
                 ["exec", "--interactive=invalid", "app", "true"],
                 ["exec", "--dry-run", "app"]):
        run(args, 1, [])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        root = Path(directory)
        (root / "compose.yaml").write_text("services: {app: {image: alpine}}\n")
        with socketserver.UnixStreamServer(str(root / "sock"), Engine) as server:
            worker = threading.Thread(target=server.serve_forever)
            worker.start()
            try:
                exercise(Path(sys.argv[1]).resolve(), root, server)
            finally:
                server.shutdown()
                worker.join()
    print("Compose exec dry-run, interactive input, privileged and tty flags passed")
