"""Exercise Compose run stdin, EOF and cancellation on a disposable Engine socket."""
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios


IDENTITY = "a" * 64
PREFIX = f"/v1.52/containers/{IDENTITY}"
PAYLOAD = b"input\x00with\nnewline\n" * 4096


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
    conn.sendall(f"HTTP/1.1 {status}\r\nConnection: close\r\n"
                 f"Content-Length: {len(data)}\r\n\r\n".encode() + data)
    conn.close()


def frame(channel, payload):
    return struct.pack(">B3xI", channel, len(payload)) + payload


def exercise(wick, root, listener, options, interactive, detached=False, cancel=False,
             progress=None, dependency=False, quiet=False, missing=False, quiet_pull=False,
             tty=False, terminal_flags=("-T",), retained=False, failed_start=False, override_dry=False):
    env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{root}/sock")
    # A file avoids blocking the test driver while the CLI waits for create/start.
    with tempfile.TemporaryFile() as input_file:
        input_file.write(PAYLOAD)
        input_file.seek(0)
        args = [wick, "compose", "-p", "wire"]
        if progress:
            args += ["--progress", progress]
        if override_dry:
            args.append("--dry-run")
        guest = ["echo", "--interactive=false", "--quiet", "--dry-run"]
        args += ["run", *([] if retained else ["--rm"]), *terminal_flags, *options, "app", *guest]
        with subprocess.Popen(args, cwd=root, env=env, stdin=input_file,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                images = [dict(name="busybox", digest=None if missing else "sha256:" + "b" * 64)]
                if dependency:
                    images *= 2
                query = "/v1.52/wick/compose/v1?images=" + ",".join(i["name"] for i in images)
                conn, _ = request(listener, "GET", query)
                reply(conn, "200 OK", json.dumps(dict(capacity=32, containers=[], images=images, volumes="-v" in options,
                    publish=False, export_path=None, writable=False)).encode())
                if missing:
                    conn, _ = request(listener, "POST", "/v1.52/images/create?fromImage=busybox&tag=latest")
                    reply(conn, "200 OK", b'{"id":"abcdefabcdef","status":"Already exists"}\n' +
                          b'{"status":"Digest: sha256:' + b'b' * 64 + b'"}\n')
                if dependency:
                    dep_id = "c" * 64
                    conn, body = request(listener, "POST", "/v1.52/containers/create?name=wire-dep-1")
                    assert json.loads(body)["WickCompose"]["service"] == "dep"
                    reply(conn, "201 Created", json.dumps({"Id": dep_id}).encode())
                    conn, _ = request(listener, "POST", f"/v1.52/containers/{dep_id}/start")
                    reply(conn, "204 No Content")
                conn, body = request(listener, "POST", "/v1.52/containers/create?name=wire-run-")
                create = json.loads(body)
                assert create.get("OpenStdin", False) == interactive, create
                assert create.get("Tty", False) == tty, create
                assert create.get("AttachStdin", False) == interactive, create
                assert create.get("StdinOnce", False) == interactive, create
                assert create["AttachStdout"] and create["AttachStderr"], create
                if "-v" in options:
                    mount, = create["HostConfig"]["Mounts"]
                    assert mount["Target"] == "/data" and mount["Source"].startswith("anon"), mount
                assert create["Cmd"] == guest
                assert create["HostConfig"].get("AutoRemove", False) == (not retained)
                reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
                if detached:
                    conn, _ = request(listener, "POST", PREFIX + "/start")
                    reply(conn, "204 No Content")
                    assert proc.communicate(timeout=5) == ((IDENTITY + "\n").encode(), b"")
                    assert proc.returncode == 0
                else:
                    route = "/attach?stream=1" + ("&stdin=1" if interactive else "")
                    attach, _ = request(listener, "POST", PREFIX + route + "&stdout=1&stderr=1")
                    with attach:
                        attach.sendall(b"HTTP/1.1 101 Switching Protocols\r\n\r\n")
                        condition = "next-exit" if retained else "removed"
                        waiter, _ = request(listener, "POST", PREFIX + "/wait?condition=" + condition)
                        with waiter:
                            waiter.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
                            conn, _ = request(listener, "POST", PREFIX + "/start")
                            if failed_start:
                                reply(conn, "409 Conflict", b'{"message":"failed start"}')
                                conn, _ = request(listener, "DELETE", PREFIX + "?force=1")
                                reply(conn, "204 No Content")
                                proc.communicate(timeout=5)
                                assert proc.returncode != 0
                                return
                            reply(conn, "204 No Content")
                            if tty:
                                conn, _ = request(listener, "POST", PREFIX + "/resize?h=24&w=80")
                                reply(conn, "200 OK")
                            if cancel:
                                proc.send_signal(signal.SIGTERM)
                                if retained:
                                    conn, _ = request(listener, "POST", PREFIX + "/kill?signal=15")
                                else:
                                    conn, _ = request(listener, "DELETE", PREFIX + "?force=1")
                                reply(conn, "204 No Content")
                            else:
                                if tty:
                                    attach.sendall(b"ready\nwarning\n")
                                else:
                                    attach.sendall(frame(1, b"ready\n") + frame(2, b"warning\n"))
                                if interactive:
                                    received = bytearray()
                                    while (chunk := attach.recv(32768)):
                                        received.extend(chunk)
                                        assert len(received) <= len(PAYLOAD)
                                    assert received == PAYLOAD
                                else:
                                    assert not select.select([attach], [], [], 0.1)[0]
                                attach.shutdown(socket.SHUT_WR)
                                waiter.sendall(b'{"StatusCode":17}')
                    if "-v" in options and not retained:
                        conn, _ = request(listener, "DELETE", "/v1.52/volumes/" + mount["Source"])
                        reply(conn, "204 No Content")
                    stdout, stderr = proc.communicate(timeout=5)
                    assert proc.returncode == (143 if cancel else 17), (stdout, stderr)
                    if not cancel:
                        expected = b"ready\n"
                        if dependency and not quiet:
                            expected = b"create dep\nstart dep\n" + expected
                        if missing and not quiet_pull and not quiet:
                            assert stdout.startswith(b"pull "), stdout
                            expected = stdout.splitlines(keepends=True)[0] + expected
                        if tty:
                            assert (stdout, stderr) == (expected + b"warning\n", b"")
                        else:
                            assert (stdout, stderr) == (expected, b"warning\n"), (stdout, stderr)
                assert not select.select([listener], [], [], 0)[0]
            except socket.timeout:
                if proc.poll() is not None:
                    raise AssertionError(proc.communicate())
                raise
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()


def terminal_session(wick, root, listener):
    env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{root}/sock")
    master, slave = pty.openpty()
    saved = termios.tcgetattr(slave)
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 31, 97, 0, 0))
    proc = subprocess.Popen([wick, "compose", "-p", "wire", "run", "--rm", "-q",
                             "app", "sh"], cwd=root, env=env, stdin=slave, stdout=slave,
                            stderr=subprocess.PIPE)
    try:
        conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1?images=busybox")
        reply(conn, "200 OK", json.dumps(dict(capacity=32, containers=[],
              images=[dict(name="busybox", digest="sha256:" + "b" * 64)],
              volumes=False, publish=False, export_path=None, writable=False)).encode())
        conn, body = request(listener, "POST", "/v1.52/containers/create?name=wire-run-")
        create = json.loads(body)
        assert create["Tty"] and create["OpenStdin"] and create["AttachStdin"], create
        reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
        attach, _ = request(listener, "POST", PREFIX + "/attach?stream=1&stdin=1&stdout=1&stderr=1")
        with attach:
            attach.sendall(b"HTTP/1.1 101 Switching Protocols\r\n\r\n")
            waiter, _ = request(listener, "POST", PREFIX + "/wait?condition=removed")
            with waiter:
                waiter.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
                conn, _ = request(listener, "POST", PREFIX + "/start")
                reply(conn, "204 No Content")
                conn, _ = request(listener, "POST", PREFIX + "/resize?h=31&w=97")
                reply(conn, "200 OK")
                assert termios.tcgetattr(slave) != saved
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 43, 125, 0, 0))
                proc.send_signal(signal.SIGWINCH)
                conn, _ = request(listener, "POST", PREFIX + "/resize?h=43&w=125")
                reply(conn, "200 OK")
                os.write(master, b"input\n")
                received = bytearray()
                while len(received) < 6:
                    chunk = attach.recv(6 - len(received))
                    assert chunk, received
                    received.extend(chunk)
                assert received == b"input\n"
                attach.sendall(b"tty-output\r\n")
                attach.shutdown(socket.SHUT_WR)
                waiter.sendall(b'{"StatusCode":17}')
        assert proc.wait(timeout=5) == 17, proc.stderr.read()
        assert termios.tcgetattr(slave) == saved
        assert select.select([master], [], [], 1)[0]
        assert b"tty-output\r\n" in os.read(master, 4096)
        assert not proc.stderr.read()
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        os.close(slave)
        os.close(master)



with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
    root = Path(directory)
    (root / "compose.yaml").write_text("services: {app: {image: busybox, network_mode: none}}\n")
    listener.bind(str(root / "sock"))
    listener.settimeout(5)
    listener.listen()
    wick = Path(sys.argv[1]).resolve()
    for options, expected in (([], True), (["-i"], True), (["--interactive"], True),
                              (["--interactive=false"], False),
                              (["--interactive=false", "--interactive=true"], True)):
        exercise(wick, root, listener, options, expected)
    exercise(wick, root, listener, [], True, retained=True)
    for keep in (True, False):
        exercise(wick, root, listener, ["-v", "/data"], True, retained=keep)
    exercise(wick, root, listener, ["--dry-run=false"], True, retained=True, override_dry=True)
    exercise(wick, root, listener, ["--rm", "--rm=false", "--no-deps=false", "--build=false",
             "--service-ports=false", "--no-recreate=false"], True, retained=True)
    exercise(wick, root, listener, ["-i=false"], False, retained=True, cancel=True)
    exercise(wick, root, listener, [], True, retained=True, failed_start=True)
    # Explicit false overrides service stdin_open; detached jobs never attach.
    (root / "compose.yaml").write_text("services: {app: {image: busybox, network_mode: none, stdin_open: true}}\n")
    exercise(wick, root, listener, ["--interactive=false"], False)
    exercise(wick, root, listener, ["-d", "--interactive=false"], False, detached=True)
    exercise(wick, root, listener, ["-d", "-i"], True, detached=True)
    exercise(wick, root, listener, ["-i"], True, cancel=True)
    # Compare quiet with explicit plain progress while exercising dependency startup.
    (root / "compose.yaml").write_text("services: {app: {image: busybox, network_mode: none, "
                                      "depends_on: [dep]}, dep: {image: busybox, network_mode: none}}\n")
    exercise(wick, root, listener, ["--quiet-build", "--quiet-pull"], True,
             progress="plain", dependency=True, missing=True, quiet_pull=True)
    exercise(wick, root, listener, ["--quiet-pull", "--quiet-pull=false"], True,
             progress="plain", dependency=True, missing=True)
    for flags, quiet in ((["--quiet"], True), (["-q"], True), (["--quiet=true"], True),
                         (["-q", "--quiet=false"], False),
                         (["--quiet=false", "-q"], True)):
        exercise(wick, root, listener, flags, True, progress="plain", dependency=True, quiet=quiet)
    (root / "compose.yaml").write_text("services: {app: {image: busybox, network_mode: none}}\n")
    exercise(wick, root, listener, ["-dq"], True, detached=True, quiet=True)
    exercise(wick, root, listener, ["-q"], True, cancel=True, quiet=True)
    for flags, tty in (([], False), (["-t"], True), (["--tty"], True),
                       (["--tty=false"], False), (["-t=false"], False),
                       (["-t", "--tty=false"], False), (["-t=false", "--tty"], True),
                       (["--no-TTY=false"], True), (["--no-tty"], False)):
        exercise(wick, root, listener, ["-i=false"], False, tty=tty, terminal_flags=flags)
        exercise(wick, root, listener, ["-d", "-i=false"], False, detached=True,
                 tty=tty, terminal_flags=flags)
    terminal_session(wick, root, listener)
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    invalid = subprocess.run([wick, "compose", "run", "--rm", "--interactive=invalid", "app"],
                             cwd=root, env=env, capture_output=True, timeout=5)
    assert invalid.returncode == 1 and not invalid.stdout
    invalid = subprocess.run([wick, "compose", "run", "--rm", "--quiet=invalid", "app"],
                             cwd=root, env=env, capture_output=True, timeout=5)
    assert invalid.returncode == 1 and not invalid.stdout
    # Rejection of interactive TTY flags requires non-terminal stdin.
    for flags in (["-t", "-T"], ["--no-TTY=false", "--tty=false"], ["--tty=invalid"], ["-it"], ["-dit"]):
        invalid = subprocess.run([wick, "compose", "run", "--rm", *flags, "app"],
                                 cwd=root, env=env, stdin=subprocess.DEVNULL,
                                 capture_output=True, timeout=5)
        assert invalid.returncode == 1 and not invalid.stdout, invalid
    assert not select.select([listener], [], [], 0)[0]
    print("Verified Compose run quiet progress, stdin options, output, exit status and cancellation")
