"""Compare fixed and variable Wick output using the same disposable source tree."""

import json
from pathlib import Path
import re
import select
import socket
from statistics import median
import struct
import sys
import tempfile
import time

from cache_bench import seed_hash, source_state
from client_bench import expected_stream, headers
from schedule_test import clients, launch


def decode(raw):
    """Docker Engine v1.52 attach multiplexing, independent of pipe boundaries."""
    streams = [bytearray(), bytearray()]
    offset = 0
    while offset < len(raw):
        number, padding, size = struct.unpack_from(">B3sI", raw, offset)
        offset += 8
        if number not in (1, 2) or padding != bytes(3) or not 0 < size <= 16384:
            raise RuntimeError("bad attach header")
        if offset + size > len(raw):
            raise RuntimeError("truncated attach frame")
        streams[number - 1].extend(raw[offset:offset + size])
        offset += size
    return streams


def drain(conn):
    data = bytearray()
    while len(data) <= 9 * 1024 * 1024:
        chunk = conn.recv(65536)
        if not chunk:
            return data
        data.extend(chunk)
    raise RuntimeError("excess fixture output")


def exercise(connect, root, groups, variable, expected, before):
    request, create, attach, wait, status = clients(connect, root)

    def start(fixture):
        name = create(cache=fixture == "build", fixture=fixture)
        reader = attach(name)
        waiter = wait(name)
        headers(request(name + "/start"), 204)
        return name, reader, waiter

    def finish(job, code=0):
        name, reader, waiter = job
        raw = drain(reader)
        status(waiter, code)
        headers(request(name, "DELETE"), 204)
        return raw

    def inspected(job):
        raw = finish(job)
        stdout, stderr = decode(raw)
        match = re.fullmatch(
            rb"tree wick files=(\d+) first_ns=(\d+) warm_median_ns=(\d+) warm_max_ns=(\d+)\n",
            stdout)
        if not match or int(match[1]) != groups * 12 or stderr != b"inspecting /src\n":
            raise RuntimeError(f"bad inspection: {stdout!r} {stderr!r}")
        return int(match[3]) / 1e6

    def built(job, state):
        stdout, stderr = decode(finish(job))
        pattern = rb"ready\ntree cache (\w+) total_ns=(\d+) flush_ns=(\d+)\ncache (\w+)\n"
        report = re.fullmatch(pattern, stdout)
        if stderr or not report or report[1] != state or report[4] != state:
            raise RuntimeError(f"bad build: {stdout!r} {stderr!r}")
        if (int(report[3]) == 0) != (state == b"hit"):
            raise RuntimeError("unexpected cache publication")

    create(fixture="build", invalid=True)
    create(fixture="inspect", cache=True, invalid=True)
    alone = inspected(start("inspect"))
    scan = start("inspect")
    built(start("build"), b"cold")
    paired = inspected(scan)
    built(start("build"), b"hit")

    bulk = "relay" if variable else None
    blocked = start(bulk)
    if not blocked[1].recv(1, socket.MSG_PEEK):
        raise RuntimeError("producer exited before backpressure")
    inspected(start("inspect"))
    if select.select([blocked[2]], [], [], 0)[0]:
        raise RuntimeError("exit delivered with blocked output outstanding")
    began = time.monotonic_ns()
    headers(request(blocked[0] + "/kill"), 204)
    status(blocked[2], 137)
    kill_us = (time.monotonic_ns() - began) / 1000
    blocked[1].close()
    headers(request(blocked[0], "DELETE"), 204)

    if source_state(root) != before:
        raise RuntimeError("guest modified the read-only tree")
    source = root / "pkg0/mod0.zig"
    replacement = source.with_suffix(".tmp")
    replacement.write_bytes(b"pub const value: u32 = 7;\n")
    replacement.replace(source)
    before[source.relative_to(root)] = (source.stat().st_mtime_ns, source.read_bytes())
    time.sleep(0.01)  # Exceed the 1 ms entry and attribute TTL.
    built(start("build"), b"changed")
    built(start("build"), b"hit")
    # The strict tree verifier should now fail, with only stderr and a real exit code.
    if decode(finish(start("inspect"), 124)) != [b"", b"inspecting /src\n"]:
        raise RuntimeError("unexpected output after source change")

    job = start(bulk)
    headers(request(blocked[0] + "/kill"), 404)
    began = time.monotonic_ns()
    raw = drain(job[1])
    elapsed = time.monotonic_ns() - began
    if decode(raw) != expected:
        raise RuntimeError("per-stream output mismatch")
    status(job[2], 7)
    headers(request(job[0], "DELETE"), 204)
    headers(request("wick/shutdown"), 204)
    return dict(alone_ms=alone, paired_ms=paired, kill_us=kill_us,
                mib_s=sum(map(len, expected)) * 1e9 / elapsed / 2**20)


def main(probe, seed, mode, groups, rounds, kernel):
    groups, rounds, seed = int(groups), int(rounds), Path(seed)
    if not 1 <= groups <= 384 or not 1 <= rounds <= 64:
        raise ValueError("invalid tree or replay size")
    original = seed_hash(seed)
    expected = decode(expected_stream())
    results = {"fixed": [], "stream": []}
    for n in range(rounds):
        for policy in results if n % 2 == 0 else reversed(results):
            with tempfile.TemporaryDirectory() as folder:
                root = Path(folder).resolve()
                for group in range(groups):
                    package = root / f"pkg{group}"
                    package.mkdir()
                    for i in range(12):
                        line = f"pub const value: u32 = {12 * group + i};\n"
                        (package / f"mod{i}.zig").write_text(line)
                before = source_state(root)

                def run(connect, path):
                    return exercise(connect, root, groups, policy == "stream", expected, before)

                row, log = launch(probe, seed, mode, kernel, root, run)
                if original != seed_hash(seed) or before != source_state(root):
                    raise RuntimeError("unexpected fixture modification")
                if log.count("VM resources released") != 1:
                    raise RuntimeError("missing teardown")
                [cpu] = re.findall(r"schedule polls=.* cpu_ns=(\d+)", log)
                row["cpu_ms"] = int(cpu) / 1e6
                results[policy].append(row)
                print(policy, row, flush=True)
    for policy, rows in results.items():
        metrics = {k: round(median(r[k] for r in rows), 3) for k in rows[0]}
        print(json.dumps(dict(policy=policy, rounds=rounds, medians=metrics)))


if __name__ == "__main__":
    main(*sys.argv[1:])
