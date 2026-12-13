"""External Docker Engine v1.52 fixture clients for the Wick live grant probe."""

import json
import queue
import socket
import struct
import subprocess
import sys
import threading
import time
from contextlib import ExitStack


def expected_stream():
    # Independent Docker multiplex framing, including the final short stdout record.
    data = bytearray()
    pattern = bytes(range(256)) * 16
    for i in range(2049):
        size = 137 if i == 2048 else 4096
        data.extend(struct.pack(">B3xI", 1 + i % 2, size))
        data.extend(struct.pack("<I", i))
        data.extend(pattern[4:size])
    return data


def headers(sock, status):
    raw = bytearray()
    while not raw.endswith(b"\r\n\r\n"):
        chunk = sock.recv(1)
        if not chunk or len(raw) >= 2048:
            raise RuntimeError(f"bad HTTP response: {raw[:100]}")
        raw.extend(chunk)
    codes = status if isinstance(status, tuple) else (status,)
    if not any(raw.startswith(f"HTTP/1.1 {code} ".encode()) for code in codes):
        raise RuntimeError(f"expected HTTP {status}, got {raw[:100]}")


def body(sock):
    data = bytearray()
    while len(data) <= 65536:
        block = sock.recv(4096)
        if not block:
            return bytes(data)
        data.extend(block)
    raise RuntimeError("oversized reply")


def receive(sock, output):
    while output:
        n = sock.recv_into(output)
        if not n:
            raise RuntimeError("short stream")
        output = output[n:]


def exercise(connect, root, mixed, expected, reset=False, scheduled=False, stalled=False):
    def post(path, payload=b""):
        upgrade = "Connection: Upgrade\r\nUpgrade: tcp\r\n" if "/attach?" in path else ""
        request = (f"POST /v1.52/containers/{path} HTTP/1.1\r\nHost: localhost\r\n"
                   f"{upgrade}Content-Length: {len(payload)}\r\n\r\n").encode() + payload
        sock = connect()
        sock.sendall(request)
        return sock

    def start(i):
        network = mixed and i in (2, 3)
        mounts = [dict(Type="bind", Source=str(root), Target="/src", ReadOnly=True)]
        if network:
            mounts.append(dict(Type="volume", Source="wick-build", Target="/cache"))
        host = dict(AutoRemove=True, NetworkMode="wick-local" if network else "none", Mounts=mounts)
        config = dict(Image="wick-fixture:latest", HostConfig=host)
        if stalled and i in (1, 4):
            config["Cmd"] = ["silent" if i == 1 else "pause_err"]
        create = post("create", json.dumps(config).encode())
        headers(create, 201)
        name = json.loads(body(create))["Id"]
        if name != f"{i:064d}":
            raise RuntimeError("unexpected generation")
        attach = post(name + "/attach?stream=1&stdout=1&stderr=1")
        headers(attach, 101)
        wait = post(name + "/wait?condition=not-running")
        headers(wait, 200)
        headers(post(name + "/start"), 204)
        return attach, wait

    def waited(wait, code):
        if json.loads(body(wait)) != {"StatusCode": code}:
            raise RuntimeError("unexpected wait status")

    samples = []
    for victim, peer in ((1, 2), (4, 3)):
        jobs = {i: start(i) for i in sorted((victim, peer))}
        stream, waiter = jobs[peer]
        output = bytearray(len(expected))
        prefix = 12 * (4096 + 8)
        receive(stream, memoryview(output)[:prefix])
        # Leave the next batch undrained. The server must still read kill.
        path = f"{victim:064d}/kill?signal=KILL"
        headers(post(f"{99:064d}/kill"), 404)
        if not scheduled:
            headers(post(f"{peer:064d}/kill"), 409)
        headers(post(f"{victim:064d}/kill?signal=STOP"), 400)
        if victim == 4:
            jobs[victim][0].close()
        # Match the 6c timer dwell so UDP and cache work get the same head start.
        time.sleep(0.010)
        before = time.monotonic_ns()
        kill = post(path)
        if reset:
            if kill.recv(1):
                raise RuntimeError("reset acknowledged an unverified kill")
            return []
        duplicate = post(path)
        waited(jobs[victim][1], 137)
        end = time.monotonic_ns()
        headers(kill, 204)
        receive(stream, memoryview(output)[prefix:])
        done = time.monotonic_ns()
        # Race a request against the producer's final wait. Completion
        # owns the generation once the short tail is delivered.
        if not scheduled:
            late = post(f"{peer:064d}/kill")
        if stream.recv(1) or output != expected:
            raise RuntimeError("corrupt attach stream")
        waited(waiter, 7)
        # The accepted generation has been auto-removed. A queued duplicate
        # must not cancel its successor.
        headers(duplicate, (404, 409) if scheduled else 404)
        if not scheduled:
            headers(late, 404)
        samples.append(((end - before) / 1000, (len(output) - prefix) * 1e9 / (done - end) / 2**20))

    if scheduled:
        partial = connect()
        partial.sendall(b"GET /v1.52/_pi")
        final = [start(5), start(6)]
        outputs = [bytearray(len(expected)) for _ in final]
        began = time.monotonic_ns()
        for offset in range(0, len(expected), 16384):
            for (stream, _), output in zip(final, outputs):
                receive(stream, memoryview(output)[offset:offset + 16384])
        rate = 2 * len(expected) * 1e9 / (time.monotonic_ns() - began) / 2**20
        for (stream, waiter), output in zip(final, outputs):
            if stream.recv(1) or output != expected:
                raise RuntimeError("bad concurrent output")
            waited(waiter, 7)
        partial.sendall(b"ng HTTP/1.1\r\nHost: localhost\r\n\r\n")
        headers(partial, 200)
        shutdown = connect()
        shutdown.sendall(b"POST /wick/shutdown HTTP/1.1\r\nHost: localhost\r\n"
                         b"Content-Length: 0\r\n\r\n")
        headers(shutdown, 204)
        return samples, rate

    final = [start(5), start(6)]
    for stream, waiter in final:
        waited(waiter, 137)
        data = body(stream)
        if not data or not expected.startswith(data):
            raise RuntimeError("bad stream at shutdown")
    return samples


def run(probe, root, seed, kernel, mixed, inherited, recovery=False, policy="clients"):
    expected = expected_stream()
    scheduled = policy != "clients"
    # Each scheduled boot uses 24 requests across two cancellations,
    # eight requests for dual readers, one partial ping and one explicit shutdown.
    count = 2 * (24 + 8 + 2) if scheduled else 72 + (12 if recovery else 0)
    with ExitStack() as stack:
        clients, servers = [], []
        mode = "interruptible" if policy == "stalled" else policy
        if inherited:
            for _ in range(count):
                client, server = socket.socketpair()
                clients.append(stack.enter_context(client))
                servers.append(stack.enter_context(server))
            mode += "=" + ",".join(str(s.fileno()) for s in servers)
        child = subprocess.Popen([probe, root, seed, kernel, mode], pass_fds=[s.fileno() for s in servers],
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        for server in servers:
            server.close()
        logs, paths = [], queue.Queue()

        def collect():
            for line in child.stdout:
                logs.append(line)
                if "DOCKER_HOST=unix://" in line:
                    paths.put(line.split("unix://", 1)[1].strip())
            paths.put(None)

        reader = threading.Thread(target=collect)
        reader.start()
        trials = []
        try:
            for boot in range(-int(recovery), 2):
                path = None if inherited else paths.get(timeout=15)

                def connect():
                    if inherited:
                        client = clients.pop(0)
                    else:
                        if not path:
                            raise RuntimeError("missing socket path")
                        client = stack.enter_context(socket.socket(socket.AF_UNIX))
                        client.settimeout(10)
                        client.connect(path)
                    client.settimeout(10)
                    return client

                trials.append(exercise(connect, root, mixed, expected, boot < 0,
                                       scheduled, policy == "stalled"))
            if child.wait(timeout=15) or clients:
                raise RuntimeError("unclean client shutdown")
        except BaseException:
            child.kill()
            child.wait()
            reader.join()
            sys.stderr.write("".join(logs[-24:]))
            raise
        finally:
            reader.join()
        return "".join(logs), trials[-2:]
