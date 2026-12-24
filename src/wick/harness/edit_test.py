"""Compare warm VirtioFS visibility after completed host edits, without sleeps."""

import os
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
from client_bench import headers, receive
from schedule_test import clients, launch
from stream_test import decode, drain


def lines(conn, pending):
    for _ in range(128):
        header = bytearray(8)
        receive(conn, memoryview(header))
        stream, pad, size = struct.unpack(">B3sI", header)
        if stream != 1 or pad != bytes(3) or not 0 < size <= 16384:
            raise RuntimeError("invalid edit report")
        chunk = bytearray(size)
        receive(conn, memoryview(chunk))
        pending.extend(chunk)
        while b"\n" in pending:
            end = pending.index(b"\n")
            line = bytes(pending[:end])
            del pending[:end + 1]
            yield line
        if len(pending) > 160:
            raise RuntimeError("oversized edit report")


def declaration(value):
    return f"pub const value: u32 = {value};\n".encode()


def stamp(path, value):
    seconds = 1_700_000_000 + value
    os.utime(path, (seconds, seconds))


def exercise(connect, root, groups, before):
    request, create, attach, wait, status = clients(connect, root)

    def start(fixture):
        name = create(cache=fixture == "edits", fixture=fixture)
        reader, waiter = attach(name), wait(name)
        headers(request(name + "/start"), 204)
        return name, reader, waiter

    scans = [start("inspect"), start("inspect")]
    warm = []
    for name, reader, waiter in scans:
        stdout, stderr = decode(drain(reader))
        status(waiter, 0)
        headers(request(name, "DELETE"), 204)
        match = re.fullmatch(rb"tree wick files=(\d+) first_ns=\d+ warm_median_ns=(\d+) warm_max_ns=\d+\n", stdout)
        if not match or int(match[1]) != groups * 12 or stderr != b"inspecting /src\n":
            raise RuntimeError("bad concurrent scan")
        warm.append(int(match[2]) / 1e6)

    create(fixture="edits", invalid=True)
    blocked = start("relay")
    if not blocked[1].recv(1, socket.MSG_PEEK):
        raise RuntimeError("missing relay output")
    pkg = root / "pkg0"
    source, aux, moved = (pkg / f"{name}.zig" for name in ("mod0", "aux", "moved"))
    marker = root / ".step"
    marker.write_bytes(bytes(1))
    name, reader, waiter = start("edits")
    pending = bytearray()
    reports = lines(reader, pending)

    def build(expected):
        line = next(reports)
        if not re.fullmatch(rb"tree cache " + expected + rb" total_ns=\d+ flush_ns=\d+", line):
            raise RuntimeError(f"unexpected build {line!r}")

    build(b"cold")
    samples = []
    with marker.open("r+b") as signal:
        for step in range(1, 21):
            cycle, phase = divmod(step - 1, 5)
            if next(reports) != b"ready":
                raise RuntimeError("missing warm lookup")
            if phase == 0:
                with source.open("r+b") as out:
                    out.write(declaration(2 * cycle + 1))
                stamp(source, 2 * cycle + 1)
            elif phase == 1:
                tmp = pkg / "replacement"
                tmp.write_bytes(declaration(2 * cycle + 2))
                stamp(tmp, 2 * cycle + 2)
                tmp.replace(source)
            elif phase == 2:
                aux.write_bytes(b"extra")
            elif phase == 3:
                aux.rename(moved)
            else:
                moved.unlink()
            began = time.monotonic_ns()
            if os.pwrite(signal.fileno(), bytes([step]), 0) != 1:
                raise RuntimeError("short marker write")
            seen = next(reports)
            elapsed = time.monotonic_ns() - began
            match = re.fullmatch(rb"seen (\d+)", seen)
            if not match:
                raise RuntimeError(f"unexpected observation {seen!r}")
            build(b"changed" if phase < 2 else b"hit")
            samples.append((phase, int(match[1]), elapsed / 1000, (time.monotonic_ns() - began) / 1000))
    if pending or drain(reader):
        raise RuntimeError("excess edit output")
    status(waiter, 0)
    headers(request(name, "DELETE"), 204)
    if select.select([blocked[2]], [], [], 0)[0]:
        raise RuntimeError("relay exited while blocked")
    headers(request("wick/shutdown"), 204)
    status(blocked[2], 137)
    blocked[1].close()
    before[source.relative_to(root)] = (source.stat().st_mtime_ns, declaration(8))
    before[marker.relative_to(root)] = (marker.stat().st_mtime_ns, bytes([20]))
    return median(warm), samples


def main(probe, seed, mode, groups, rounds, kernel):
    groups, rounds, seed = int(groups), int(rounds), Path(seed)
    if not 1 <= groups <= 384 or not 1 <= rounds <= 64:
        raise ValueError("invalid tree or replay size")
    original = seed_hash(seed)
    policies = ["strict", "cached", "attrs", "fresh"]
    for n in range(rounds):
        for policy in policies[n % len(policies):] + policies[:n % len(policies)]:
            with tempfile.TemporaryDirectory() as folder:
                root = Path(folder).resolve()
                for group in range(groups):
                    pkg = root / f"pkg{group}"
                    pkg.mkdir()
                    for i in range(12):
                        (pkg / f"mod{i}.zig").write_bytes(declaration(12 * group + i))
                stamp(root / "pkg0/mod0.zig", 0)
                before = source_state(root)

                def run(connect, path):
                    return exercise(connect, root, groups, before)

                (warm, rows), log = launch(probe, seed, mode, kernel, root, run, policy=policy)
                if original != seed_hash(seed) or before != source_state(root):
                    raise RuntimeError("unexpected fixture modification")
                if log.count("VM resources released") != 1:
                    raise RuntimeError("missing teardown")
                [cpu] = re.findall(r"schedule polls=.* cpu_ns=(\d+)", log)
                [counts] = re.findall(r"visibility (lookup=.*)", log)
                operations = ("overwrite", "replace", "create", "rename", "remove")
                stale = [operations[phase] for phase, retries, _, _ in rows if retries]
                print(policy, counts, f"cpu_ms={int(cpu)/1e6:.2f} warm_ms={warm:.2f}",
                      f"seen_us={median(r[2] for r in rows):.1f} max_us={max(r[2] for r in rows):.1f}",
                      f"build_us={median(r[3] for r in rows):.1f} stale={stale}", flush=True)
                if stale and policy != "cached":
                    raise RuntimeError("zero name TTL visibility regression")


if __name__ == "__main__":
    main(*sys.argv[1:])
