"""Run matched warm edit/build cycles in disposable ARM64 guests."""

from collections import defaultdict, deque
import json
import math
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import sys
import tempfile
import threading

MODES = {"parked": "0", "continuous": "2048", "burst": "demand=2048"}
CASES = ("leaf", "root", "competing", "large")
INPUT_BYTES = 95 * 128 + 65536 + 8


def part(group, index, revision):
    size = 65536 if (group, index) == (7, 11) else 128
    if size == 65536:
        return bytes([revision]) * size
    return bytes([revision]) + bytes([group * 12 + index]) * (size - 1)


def populate(root):
    for group in range(8):
        package = root / f"pkg{group}"
        package.mkdir()
        (package / "dep").write_bytes(bytes([255 if not group else (group - 1) // 2]))
        for index in range(12):
            (package / f"part{index}").write_bytes(part(group, index, 0))
    (root / ".step").write_bytes(bytes(1))


def edit(root, step, marker):
    if not 1 <= step <= 16:
        raise ValueError("invalid edit sequence")
    group, index = ((6, 0), (0, 0), (0, 0), (7, 11))[(step - 1) % 4]
    target = root / f"pkg{group}/part{index}"
    tmp = target.with_suffix(".tmp")
    tmp.write_bytes(part(group, index, step))
    tmp.replace(target)
    if os.pwrite(marker.fileno(), bytes([step]), 0) != 1:
        raise RuntimeError("short marker write")


def collect(proc, root, marker):
    history = deque(maxlen=20)
    rows = {}
    step = 0
    phase = []
    cpu = None
    verified = released = False
    counters = {}
    try:
        for line in proc.stdout:
            history.append(line)
            if "Kernel panic" in line:
                raise RuntimeError("guest panic")
            if "VM resources released" in line:
                released = True
            if "visibility lookup=" in line or "cycle submissions=" in line:
                counters.update((k, int(v)) for k, v in re.findall(r"(\w+)=(\d+)", line))
            match = re.search(r"cycle_cpu_ns=(\d+) wall_ns=(\d+) requests=(\d+)", line)
            if match:
                cpu = tuple(map(int, match.groups()))
                continue
            match = re.search(r"\] cycle (.+)", line)
            if not match:
                continue
            event = match[1].strip()
            if cpu is None:
                raise RuntimeError("missing CPU sample")
            if event == "edit":
                step += 1
                edit(root, step, marker)
            elif event == "verified":
                verified = True
            elif event in ("begin", "idle", "end"):
                if event != ("begin", "idle", "end")[len(phase)]:
                    raise RuntimeError("out of order CPU markers")
                phase.append(cpu)
            else:
                result = re.fullmatch(
                    r"result (local|shared) (\d+) ns=(\d+) files=(\d+) bytes=(\d+) rebuilt=(\d+)",
                    event)
                if not result or int(result[2]) != step:
                    raise RuntimeError("unexpected build report")
                key = (result[1], step)
                readers = 2 if step % 4 == 3 else 1
                expected = (104, INPUT_BYTES, 8 if step % 4 in (2, 3) else 1)
                if key in rows or tuple(map(int, result.groups()[3:])) != expected:
                    raise RuntimeError("incorrect incremental work")
                (begin, _, first), (idle, start_ns, last), (end, end_ns, _) = phase
                if end_ns - start_ns < 49_000_000:
                    raise RuntimeError("short idle interval")
                if result[1] == "shared" and last - first < 104 * readers:
                    raise RuntimeError("missing shared reads")
                if not begin <= idle <= end:
                    raise RuntimeError("invalid CPU samples")
                rows[key] = dict(ms=int(result[3]) / 1e6, active_ms=(idle - begin) / 1e6,
                                 idle_ms=(end - idle) / 1e6, requests=last - first, files=104 * readers,
                                 bytes=INPUT_BYTES * readers)
                phase.clear()
            cpu = None
        if proc.wait() or not verified or not released or step != 16 or len(rows) != 32:
            raise RuntimeError("incomplete benchmark")
        if not counters.get("submissions") or not counters.get("read"):
            raise RuntimeError("missing filesystem counters")
        return rows, counters
    except BaseException:
        proc.kill()
        proc.wait()
        sys.stderr.write("".join(history))
        raise


def run(probe, image, mode):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        populate(root)
        args = [probe, root, image, MODES[mode], "0"]
        with (root / ".step").open("r+b") as marker, subprocess.Popen(
                args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
            deadline = threading.Timer(40, proc.kill)
            deadline.start()
            try:
                return collect(proc, root, marker)
            finally:
                deadline.cancel()
                deadline.join()


def main(probe, rounds, image):
    rounds = int(rounds)
    if not 1 <= rounds <= 64:
        raise ValueError("expected 1 to 64 rounds")
    samples = defaultdict(list)
    modes = list(MODES)
    for n in range(rounds):
        offset = n % len(modes)
        for mode in modes[offset:] + modes[:offset]:
            rows, counters = run(probe, image, mode)
            print(json.dumps(dict(round=n, mode=mode, **counters)), flush=True)
            for (mount, step), row in rows.items():
                policy = "local" if mount == "local" else mode
                samples[policy, CASES[(step - 1) % 4]].append(row)
    for (mode, case), rows in sorted(samples.items()):
        latency = sorted(r["ms"] for r in rows)
        stats = {k: round(median(r[k] for r in rows), 4) for k in rows[0]}
        stats["p95_ms"] = round(latency[math.ceil(0.95 * len(rows)) - 1], 4)
        print(json.dumps(dict(mode=mode, case=case, samples=len(rows), **stats)))


if __name__ == "__main__":
    main(*sys.argv[1:])
