"""Exercise Compose up --attach against a disposable socket or signed runtime."""
import argparse
from contextlib import ExitStack
import json
import os
import pty
import select
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import termios
import time

from compose_abort_on_exit_test import stop_reply
from progress_test import log_frame, respond
from docker_attach_detach_keys_test import received, request


IMAGE = "alpine:3.22"
SERVICES = ("db", "web", "worker")


def definition(worker="worker"):
    return f"""services:
  db:
    image: {IMAGE}
    command: ["sh", "-ec", "echo db-log; exec sleep 300"]
    stop_grace_period: 1s
  web:
    image: {IMAGE}
    depends_on: [db]
    command: ["sh", "-ec", "echo web-log; exec sleep 300"]
    scale: 2
    stop_grace_period: 1s
  worker:
    image: {IMAGE}
    attach: false
    command: ["sh", "-ec", "echo {worker}-log >&2; exec sleep 300"]
    stop_grace_period: 1s
"""


def environment(home):
    return dict(HOME=str(home), PATH=os.environ["PATH"])


def mock(binary, home):
    (home / "compose.yaml").write_text(definition())
    env = dict(environment(home), DOCKER_HOST=f"unix://{home}/sock")
    command = [binary, "compose", "-p", "demo", "--progress=plain", "up"]
    containers = []
    for i, (service, number) in enumerate((("db", 1), ("web", 1), ("web", 2), ("worker", 1))):
        owner = dict(project="demo", service=service, number=number, hash="c" * 64)
        containers.append(dict(id="abcd"[i] * 64, name=f"demo-{service}-{number}", owner=owner,
                               state="running", digest="sha256:" + "e" * 64, private=False,
                               published=False, bound=False))
    snapshot = dict(capacity=32, containers=containers,
                    images=[dict(name=IMAGE, digest="sha256:" + "e" * 64)] * 3,
                    volumes=False, publish=False, export_path=None, writable=False)
    # No engine socket exists yet. Invalid attachment names and combinations
    # must fail before any engine access, even during dry-run.
    for flags in (("--attach", "missing"), ("--attach", "worker", "web"),
                  ("--attach", "web,worker"), ("--attach", ""),
                  ("--attach", "web", "-d"), ("--attach", "web", "--wait"),
                  ("--dry-run", "--attach", "missing"),
                  ("--attach-dependencies", "--attach", "web"),
                  ("--attach-dependencies", "-d")):
        result = subprocess.run(command + list(flags), env=env, cwd=home,
                                capture_output=True, timeout=5)
        assert result.returncode != 0 and b"ConnectFailed" not in result.stderr, result

    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        (home / "quiet.yaml").write_text("services: {db: {attach: false}, web: {attach: true}}\n")
        quiet = [*command[:-1], "-f", "compose.yaml", "-f", "quiet.yaml", "up"]
        for prefix, flags, followers, visible, stopping in (
            (command, [], (0, 1, 2), (0, 1, 2), (3, 2, 1, 0)),
            (quiet, ["--attach-dependencies", "web"], (1, 2), (1, 2), (2, 1, 0)),
            (command, ["--attach=web", "--attach=worker", "--no-attach=worker"], (1, 2), (1, 2), ()),
            (command, ["--attach=web", "--attach", "worker", "--attach=web"],
             (1, 2, 3), (1, 2, 3), (3, 2, 1, 0)),
            (command, ["--attach", "db", "web"], (0, 1, 2), (0,), (2, 1, 0)),
            (command, ["--attach=worker"], (3,), (3,), ()),
            (command, ["worker"], (3,), (), (3,)),
            (command, ["web"], (1, 2), (1, 2), (2, 1, 0)),
            (command, ["--attach-dependencies", "web"], (0, 1, 2), (0, 1, 2), (2, 1, 0)),
            (command, ["--no-attach=web", "--no-attach=worker"], (0,), (0,), ()),
            (command, ["--attach=web", "--attach=worker", "--no-attach=web"], (3,), (3,), ()),
        ):
            capture = home / "mock-output"
            with capture.open("w") as log, subprocess.Popen(
                prefix + ["--no-recreate", *flags], env=env, cwd=home,
                stdout=log, stderr=subprocess.STDOUT,
            ) as proc, ExitStack() as streams:
                try:
                    with respond(listener, b"/wick/compose/v1?images=") as conn:
                        count = {"web": 2, "worker": 1}.get(flags[-1] if flags else None, 3)
                        conn.sendall(json.dumps(dict(snapshot, images=snapshot["images"][:count])).encode())
                    for index in followers:
                        record = containers[index]
                        stream = streams.enter_context(respond(
                            listener, f"/containers/{record['id']}/logs?".encode()))
                        stream.sendall(log_frame(2 if index == 3 else 1,
                                                 f"log-{record['name']}\n".encode()))
                    for _ in range(100):
                        output = capture.read_text()
                        assert proc.poll() is None, output
                        if all(f"log-{containers[i]['name']}" in output for i in visible):
                            break
                        time.sleep(0.05)
                    else:
                        raise AssertionError(output)
                    if stopping:
                        proc.send_signal(signal.SIGINT)
                        for index in stopping:
                            stop_reply(listener, containers[index]["id"], "204 No Content")
                    else:
                        streams.close()
                        assert not select.select([listener], [], [], 0.15)[0]
                    assert proc.wait(timeout=5) == 0, capture.read_text()
                    output = capture.read_text()
                    for index, record in enumerate(containers):
                        assert (f"log-{record['name']}" in output) == (index in visible), output
                except Exception:
                    print(capture.read_text())
                    raise
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()

        attach = [binary, "compose", "-p", "demo", "attach"]
        for flags, index, interactive in (
            (["web", "--no-stdin", "--sig-proxy=false"], 1, False),
            (["--index=2", "--no-stdin", "web"], 2, False),
            (["--index=2", "--no-stdin=false", "web"], 2, True),
        ):
            record = containers[index]
            prefix = "/v1.52/containers/" + record["id"]
            with subprocess.Popen(attach + flags, env=env, cwd=home,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as proc:
                try:
                    with respond(listener, b"/wick/compose/v1") as conn:
                        conn.sendall(json.dumps(dict(snapshot, images=[])).encode())
                    config = dict(Id=record["id"], Config=dict(Tty=False, OpenStdin=True),
                                  HostConfig=dict(AutoRemove=False), State=dict(Running=True))
                    request(listener, "GET", prefix + "/json", b"200 OK",
                            json.dumps(config).encode())
                    query = "/attach?stream=1" + ("&stdin=1" if interactive else "")
                    with request(listener, "POST", prefix + query + "&stdout=1&stderr=1",
                                 b"101 UPGRADED", hold=True) as stream:
                        with request(listener, "POST", prefix + "/wait?condition=not-running",
                                     b"200 OK", hold=True) as waiter:
                            if interactive:
                                proc.stdin.write(b"late\x00input\n")
                                proc.stdin.close()
                                received(stream, b"late\x00input\n")
                                assert stream.recv(1) == b""
                            if "--sig-proxy=false" not in flags:
                                proc.send_signal(signal.SIGUSR1)
                                request(listener, "POST", prefix + "/kill?signal=USR1",
                                        b"204 No Content")
                            stream.sendall(log_frame(1, b"attached\n"))
                            stream.shutdown(socket.SHUT_WR)
                            waiter.sendall(b'{"StatusCode":7}')
                            waiter.shutdown(socket.SHUT_WR)
                            assert proc.wait(timeout=5) == 7
                            assert proc.stdout.read() == b"attached\n"
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()


        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        prefix = "/v1.52/containers/" + containers[2]["id"]
        with subprocess.Popen(attach + ["--index=2", "--detach-keys=ctrl-a,b", "web"],
                              env=env, cwd=home, stdin=slave, stdout=slave, stderr=slave) as proc:
            try:
                with respond(listener, b"/wick/compose/v1") as conn:
                    conn.sendall(json.dumps(dict(snapshot, images=[])).encode())
                config = dict(Id=containers[2]["id"], Config=dict(Tty=True, OpenStdin=True),
                              HostConfig=dict(AutoRemove=False), State=dict(Running=True))
                request(listener, "GET", prefix + "/json", b"200 OK", json.dumps(config).encode())
                with request(listener, "POST", prefix + "/attach?stream=1&stdin=1&stdout=1&stderr=1",
                             b"101 UPGRADED", hold=True) as stream:
                    with request(listener, "POST", prefix + "/wait?condition=not-running",
                                 b"200 OK", hold=True) as waiter:
                        request(listener, "POST", prefix + "/resize?h=24&w=80", b"200 OK")
                        os.write(master, b"input\x01")
                        received(stream, b"input")
                        assert not select.select([stream], [], [], .1)[0]
                        os.write(master, b"b")
                        assert proc.wait(timeout=5) == 1
                        assert stream.recv(1) == b"" and waiter.recv(1) == b""
                        assert termios.tcgetattr(slave) == saved
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                os.close(master)
                os.close(slave)


def runtime(binary, home):
    env = environment(home)
    config = home / "compose.yaml"
    config.write_text(definition())

    def run(*args):
        return subprocess.check_output([binary, *args], env=env, cwd=home,
                                       text=True, timeout=90)

    def stack(*args):
        return run("compose", "-p", "attachtrial", "--progress=plain", *args)

    def ids():
        return set(stack("ps", "-a", "-q").splitlines())

    original = set()
    try:
        run("pull", IMAGE)
        for attempt in range(3):
            if attempt == 2:
                config.write_text(definition("replacement"))
            marker = "replacement-log" if attempt == 2 else "worker-log"
            capture = home / "output"
            with capture.open("w") as log, subprocess.Popen(
                [binary, "compose", "-p", "attachtrial", "--progress=plain",
                 "up", "--attach", "web", "--attach=worker"],
                cwd=home, env=env, stdout=log, stderr=subprocess.STDOUT,
            ) as proc:
                try:
                    for _ in range(900):
                        output = capture.read_text()
                        assert proc.poll() is None, output
                        if output.count("web-log") == 2 and marker in output:
                            break
                        time.sleep(0.1)
                    else:
                        raise AssertionError(output)
                    current = ids()
                    assert len(current) == 4
                    assert len(stack("ps", "-q").splitlines()) == 4
                    states = [record["State"] for record in json.loads(run("inspect", *sorted(current)))]
                    assert all(state["Status"] == "running" for state in states), states
                    assert "db-log" not in output, output
                    assert "db-log" in stack("logs", "db")
                    if attempt == 1:
                        assert current == original
                    if attempt == 2:
                        assert len(current & original) == 3
                    original = current
                    proc.send_signal(signal.SIGINT)
                    assert proc.wait(timeout=20) == 0
                    assert not stack("ps", "-q").strip()
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
        stack("down")
        assert not ids()

        # A detached non-TTY workload reads a line from a late subscriber.
        # A fresh process receives a new writer after starting a saved root.
        config.write_text(f"""services:
  pipe:
    image: {IMAGE}
    stdin_open: true
    command: ["sh", "-ec", "read -r line; echo got:$$line"]
""")
        stack("up", "-d")
        pipes = ids()
        stack("restart", "-t", "0", "pipe")
        assert ids() == pipes
        for line in ("first", "second"):
            if line == "second":
                stack("start", "pipe")
            result = subprocess.run([binary, "compose", "-p", "attachtrial", "attach", "pipe"],
                                    cwd=home, env=env, input=line + "\n", text=True,
                                    capture_output=True, timeout=15)
            assert result.returncode == 0 and result.stdout.strip() == "got:" + line, result
        stack("down")
        assert not ids()

        config.write_text(f"""services:
  shell:
    image: {IMAGE}
    tty: true
    stdin_open: true
    scale: 2
    command: ["sh", "-ec", "while read -r line; do echo got:$$line; done"]
""")
        stack("up", "-d")
        terminals = ids()
        assert len(terminals) == 2
        stack("restart", "-t", "0", "shell")
        assert ids() == terminals
        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        with subprocess.Popen(
            [binary, "compose", "-p", "attachtrial", "attach", "--index=2",
             "--detach-keys=ctrl-a,b", "shell"],
            cwd=home, env=env, stdin=slave, stdout=slave, stderr=slave,
        ) as proc:
            try:
                deadline = time.monotonic() + 10
                while termios.tcgetattr(slave) == saved:
                    assert proc.poll() is None and time.monotonic() < deadline
                    time.sleep(.05)
                os.write(master, b"hello\n")
                output = bytearray()
                while b"got:hello" not in output:
                    assert proc.poll() is None and time.monotonic() < deadline, output
                    if select.select([master], [], [], .1)[0]:
                        output.extend(os.read(master, 4096))
                os.write(master, b"\x01b")
                assert proc.wait(timeout=5) == 1
                assert termios.tcgetattr(slave) == saved
                assert ids() == terminals
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                os.close(master)
                os.close(slave)
        stack("down")
        assert not ids()
    finally:
        run("engine", "stop")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=Path)
    parser.add_argument("--runtime", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        (runtime if args.runtime else mock)(args.wick.resolve(), Path(directory))
    print("Compose up --attach passed")
