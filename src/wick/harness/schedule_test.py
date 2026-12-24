"""Drive Docker Engine v1.52 requests against a single warm signed guest."""

import json
import os
from pathlib import Path
import queue
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack

from cache_bench import seed_hash, source_state
from client_bench import body, expected_stream, headers, receive


def clients(connect, root):
    def request(route, method="POST", payload=b""):
        conn = connect()
        upgrade = "Connection: Upgrade\r\nUpgrade: tcp\r\n" if "/attach?" in route else ""
        wire = (f"{method} /v1.52/{route} HTTP/1.1\r\nHost: localhost\r\n"
                f"{upgrade}Content-Length: {len(payload)}\r\n\r\n").encode()
        conn.sendall(wire + payload)
        return conn

    def create(full=False, cache=False, network=False, invalid=False, fixture=None):
        mount = dict(Type="bind", Source=str(root), Target="/src", ReadOnly=True)
        host = dict(NetworkMode="wick-local" if network else "none", Mounts=[mount])
        if cache:
            host["Mounts"].append(dict(Type="volume", Source="wick-build", Target="/cache"))
        config = dict(Image="wick-fixture:latest", HostConfig=host)
        if fixture:
            config["Cmd"] = [fixture]
        data = json.dumps(config).encode()
        conn = request("containers/create", payload=data)
        if invalid:
            return headers(conn, 400)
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

    return request, create, attach, wait, status


def exercise(connect, root, path, mixed, recovery, reset=False):
    expected = expected_stream()
    request, create, attach, wait, status = clients(connect, root)

    def verify(stream):
        output = bytearray(len(expected))
        receive(stream, memoryview(output))
        if output != expected or stream.recv(1):
            raise RuntimeError("bad multiplexed output")

    if reset:
        victim = create(fixture="pause_err")
        stream = attach(victim)
        waiter = wait(victim)
        headers(request(victim + "/start"), 204)
        time.sleep(0.02)
        kill = request(victim + "/kill")
        if kill.recv(1) or waiter.recv(1) or stream.recv(1):
            raise RuntimeError("reset acknowledged cancellation or exposed partial bytes")
        return

    create(network=True, invalid=True, cache=not mixed)
    create(fixture="unsupported", invalid=True)
    create(fixture="silent", cache=True, invalid=True)
    if mixed:
        writer = create(cache=True)
        retry = create(cache=True, network=True)
        blocked = attach(writer)
        headers(request(writer + "/start"), 204)
        if not blocked.recv(1, socket.MSG_PEEK):
            raise RuntimeError("writer did not publish")
        headers(request(retry + "/start"), 409)
        headers(request(writer + "/kill"), 204)
        status(wait(writer), 137)
        blocked.close()
        headers(request(writer, "DELETE"), 204)
        peer = create()
        stalled = attach(peer)
        headers(request(peer + "/start"), 204)
        peer_wait = wait(peer)
        stream = attach(retry)
        headers(request(retry + "/start"), 204)
        output = bytearray(len(expected))
        view = memoryview(output)
        cut = 12 * (4096 + 8)
        receive(stream, view[:cut])
        time.sleep(0.010)
        issued = time.monotonic_ns()
        kill = request(peer + "/kill")
        duplicate = request(peer + "/kill")
        status(peer_wait, 137)
        end = time.monotonic_ns()
        latency_us = (end - issued) / 1000
        headers(kill, 204)
        receive(stream, view[cut:])
        rate = (len(output) - cut) * 1e9 / (time.monotonic_ns() - end) / 2**20
        headers(duplicate, 409)
        if output != expected or stream.recv(1):
            raise RuntimeError("bad mixed output")
        status(wait(retry), 7)
        stalled.close()
        for job in (peer, retry):
            headers(request(job, "DELETE"), 204)
        print(f"mixed reader {rate:.1f} MiB/s, kill and wait {latency_us:.1f} us")

    idle = connect()
    partial = connect()
    partial.sendall(b"GET /v1.52/_pi")
    first, second = create(cache=mixed, network=mixed), create()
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
    # Interrupt grants on recycled slots. Keep one withheld while another
    # producer resumes in the middle of a stderr record and drains exactly.
    stale = fourth
    for fixture in ("silent", "pause_out", "pause_err"):
        victim = create(fixture=fixture)
        blocked = attach(victim)
        waiter = wait(victim)
        headers(request(victim + "/start"), 204)
        if fixture == "silent":
            healthy = create(fixture="delayed")
            reader = attach(healthy)
            headers(request(healthy + "/start"), 204)
            verify(reader)
            status(wait(healthy), 7)
            headers(request(healthy, "DELETE"), 204)
        time.sleep(0.01)
        headers(request(stale + "/kill"), 404)
        began = time.monotonic_ns()
        kills = [request(victim + "/kill") for _ in range(2)]
        status(waiter, 137)
        headers(kills[0], 204)
        elapsed_us = (time.monotonic_ns() - began) / 1000
        headers(kills[1], 409)
        if blocked.recv(1):
            raise RuntimeError("incomplete record published")
        headers(request(victim, "DELETE"), 204)
        print(f"{fixture} cancelled in {elapsed_us:.1f} us")
        stale = victim

    # Recovery also exercises shutdown with one parked and one full stream.
    a, b = create(), create(fixture="pause_out" if recovery else None)
    pending = connect()
    pending.sendall(b"POST /")
    streams = [attach(a), attach(b)]
    waits = [wait(b), wait(a)]
    for name in (a, b):
        headers(request(name + "/start"), 204)
    for stream in streams[:1 if recovery else 2]:
        if not stream.recv(1, socket.MSG_PEEK):
            raise RuntimeError("missing attach data")
    time.sleep(0.02)
    began = time.monotonic_ns()
    headers(request("wick/shutdown"), 204)
    for conn in waits:
        status(conn, 137)
    if recovery and streams[1].recv(1):
        raise RuntimeError("shutdown exposed a partial record")
    for stream in streams:
        stream.close()
    return (time.monotonic_ns() - began) / 1e6


def launch(probe, seed, mode, kernel, root, run, reset=None, policy="scheduled"):
    with ExitStack() as stack:
        clients, servers = [], []
        arg = policy
        if mode == "connected":
            for _ in range(96):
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

            if reset:
                reset(connect, path)
                path = paths.get(timeout=10) if mode == "named" else None
            result = run(connect, path)
            if proc.wait(timeout=10):
                raise RuntimeError("probe failure")
            reader.join()
            log = "".join(logs)
            return result, log
        except BaseException:
            proc.kill()
            proc.wait()
            reader.join()
            sys.stderr.write("".join(logs[-60:]))
            raise


def main(probe, seed, mode, workload, trial, kernel):
    recovery = trial == "reset"
    mixed = workload == "mixed"
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        (root / "pkg0").mkdir()
        (root / "pkg0/mod0.zig").write_bytes(b"pub const value: u32 = 3;\n")
        seed = Path(seed)
        before = source_state(root), seed_hash(seed)

        def run(connect, path):
            return exercise(connect, root, path, mixed, recovery)

        def reset(connect, path):
            exercise(connect, root, path, mixed, recovery, reset=True)

        shutdown_ms, log = launch(probe, seed, mode, kernel, root, run, reset if recovery else None)
        if recovery:
            initial, log = log.split("Wick active control reset verified", 1)
            if "park id=2 bytes=4233" not in initial:
                raise RuntimeError("reset missed the stalled stderr grant")
        parked = set(re.findall(r"park id=(\d+) bytes=(\d+)\n", log))
        # Both the resumed and cancelled stderr generations must park.
        for size, minimum in (("0", 1), ("137", 1), ("4233", 2)):
            if sum(count == size for _, count in parked) < minimum:
                raise RuntimeError(f"missing stalled transfer at {size} bytes")
        if log.count("VM resources released") != 1:
            raise RuntimeError("expected one clean shutdown")
        if mixed:
            if log.count("hits=16 cache_ns=") != 2 or "net udp=2048 " not in log:
                raise RuntimeError("expected two warm cache trials and 2048 UDP replies")
        if before != (source_state(root), seed_hash(seed)):
            raise RuntimeError("fixture modified")
        print(f"scheduled {mode}, {13 if mixed else 10} jobs, verified streams and exits, "
              f"shutdown {shutdown_ms:.3f} ms")


if __name__ == "__main__":
    main(*sys.argv[1:])
