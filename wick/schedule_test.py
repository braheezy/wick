"""Drive Docker Engine v1.52 requests against a single warm signed guest."""

import json
import os
from pathlib import Path
import queue
import socket
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack

from cache_bench import seed_hash, source_state
from client_bench import body, expected_stream, headers, receive


def exercise(connect, root, path):
    expected = expected_stream()

    def request(route, method="POST", payload=b""):
        conn = connect()
        upgrade = "Connection: Upgrade\r\nUpgrade: tcp\r\n" if "/attach?" in route else ""
        wire = (f"{method} /v1.52/{route} HTTP/1.1\r\nHost: localhost\r\n"
                f"{upgrade}Content-Length: {len(payload)}\r\n\r\n").encode()
        conn.sendall(wire + payload)
        return conn

    def create(full=False):
        mount = dict(Type="bind", Source=str(root), Target="/src", ReadOnly=True)
        host = dict(NetworkMode="none", Mounts=[mount])
        data = json.dumps(dict(Image="wick-fixture:latest", HostConfig=host)).encode()
        conn = request("containers/create", payload=data)
        headers(conn, 409 if full else 201)
        if not full:
            return "containers/" + json.loads(body(conn))["Id"]

    def attach(job):
        conn = request(job + "/attach?stream=1&stdout=1&stderr=1")
        headers(conn, 101)
        return conn

    def wait(job):
        conn = request(job + "/wait?condition=not-running")
        headers(conn, 200)
        return conn

    def status(conn, code):
        if json.loads(body(conn)) != {"StatusCode": code}:
            raise RuntimeError("wrong exit status")

    def verify(stream):
        output = bytearray(len(expected))
        receive(stream, memoryview(output))
        if output != expected or stream.recv(1):
            raise RuntimeError("bad multiplexed output")

    idle = connect()
    partial = connect()
    partial.sendall(b"GET /v1.52/_pi")
    first, second = create(), create()
    create(full=True)
    slow = attach(second)
    headers(request(second + "/start"), 204)
    slow_wait = wait(second)
    # No reads on slow. Its socket must saturate well before 8 MiB.
    first_wait = wait(first)
    partial.sendall(b"ng HTTP/1.1\r\nHost: localhost\r\n\r\n")
    headers(partial, 200)
    idle.close()
    fast = attach(first)
    headers(request(first + "/start"), 204)
    verify(fast)
    status(first_wait, 7)
    if path:
        env = dict(os.environ, DOCKER_API_VERSION="1.52")
        env.pop("DOCKER_CONTEXT", None)
        result = subprocess.check_output(
            ["docker", "--host", "unix://" + path, "wait", first.split("/")[1]],
            env=env, text=True, timeout=10)
        if result.strip() != "7":
            raise RuntimeError("unexpected Docker CLI wait status")
    headers(request(first, "DELETE"), 204)
    third = create()
    if third in (first, second):
        raise RuntimeError("container ID reused")
    headers(request(first + "/kill"), 404)
    other = attach(third)
    headers(request(third + "/start"), 204)
    # Both attempts are outstanding before either response is read.
    kills = [request(second + "/kill?signal=9") for _ in range(2)]
    headers(kills[0], 204)
    headers(kills[1], 409)
    status(slow_wait, 137)
    slow.close()
    partial.close()
    headers(request(second, "DELETE"), 204)
    fourth = create()
    dropped = attach(fourth)
    headers(request(fourth + "/start"), 204)
    dropped.close()
    headers(request(third + "/kill"), 204)
    other.close()
    status(wait(third), 137)
    headers(request(third, "DELETE"), 204)
    status(wait(fourth), 7)
    headers(request(fourth + "/kill"), 409)
    headers(request(fourth, "DELETE"), 204)
    # Shutdown while two attach sockets are unread and a header is partial.
    a, b = create(), create()
    pending = connect()
    pending.sendall(b"POST /")
    streams = [attach(a), attach(b)]
    waits = [wait(b), wait(a)]
    for name in (a, b):
        headers(request(name + "/start"), 204)
    for stream in streams:
        if not stream.recv(1, socket.MSG_PEEK):
            raise RuntimeError("missing attach data")
    time.sleep(0.02)
    began = time.monotonic_ns()
    headers(request("wick/shutdown"), 204)
    for conn in waits:
        status(conn, 137)
    for stream in streams:
        stream.close()
    return (time.monotonic_ns() - began) / 1e6


def main(probe, seed, mode, kernel):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        (root / "pkg0").mkdir()
        (root / "pkg0/mod0.zig").write_bytes(b"pub const value: u32 = 3;\n")
        seed = Path(seed)
        before = source_state(root), seed_hash(seed)
        clients, servers = [], []
        arg = "scheduled"
        if mode == "connected":
            for _ in range(64):
                left, right = socket.socketpair()
                clients.append(stack.enter_context(left))
                servers.append(stack.enter_context(right))
            arg += "=" + ",".join(str(s.fileno()) for s in servers)
        else:
            version = subprocess.check_output(["docker", "--version"], text=True)
            if not version.startswith("Docker version 29.10.2,"):
                raise RuntimeError("expected Docker CLI 29.10.2")
        proc = subprocess.Popen([probe, root, seed, kernel, arg], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True,
                                pass_fds=[s.fileno() for s in servers])
        for server in servers:
            server.close()
        logs, paths = [], queue.Queue()

        def collect():
            for line in proc.stdout:
                logs.append(line)
                if "DOCKER_HOST=unix://" in line:
                    paths.put(line.split("unix://", 1)[1].strip())
            paths.put(None)

        reader = threading.Thread(target=collect)
        reader.start()
        try:
            path = paths.get(timeout=10) if mode == "named" else None

            def connect():
                if mode == "connected":
                    conn = clients.pop(0)
                else:
                    if not path:
                        raise RuntimeError("no listener")
                    conn = stack.enter_context(socket.socket(socket.AF_UNIX))
                    conn.settimeout(10)
                    conn.connect(path)
                conn.settimeout(10)
                return conn

            shutdown_ms = exercise(connect, root, path)
            if proc.wait(timeout=10):
                raise RuntimeError("probe failure")
            reader.join()
            if "".join(logs).count("VM resources released") != 1:
                raise RuntimeError("expected one clean shutdown")
            if before != (source_state(root), seed_hash(seed)):
                raise RuntimeError("fixture modified")
            print(f"scheduled {mode}, six jobs, one guest, verified stream and exits, "
                  f"shutdown {shutdown_ms:.3f} ms")
        except BaseException:
            proc.kill()
            proc.wait()
            reader.join()
            sys.stderr.write("".join(logs[-60:]))
            raise


if __name__ == "__main__":
    main(*sys.argv[1:])
