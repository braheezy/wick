"""Run matched warm edit/build cycles in disposable ARM64 guests."""

from collections import defaultdict, deque
import json
import math
import os
from pathlib import Path
import re
from statistics import median
import shutil
import struct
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


class Journal:
    """Fixture v1. Publish busy before touching sources, then one stable batch."""

    def __init__(self, root):
        self.root = root
        self.head = 0
        self.publish(0, [])

    def encode(self, state, records):
        if len(records) > 4:
            raise ValueError("oversized journal")
        data = struct.pack("<IBB", self.head, state, len(records))
        data += b"".join(struct.pack("<IB", generation, file) for generation, file in records)
        return data.ljust(26, bytes(1))

    def publish(self, state, records):
        tmp = self.root / ".pending"
        tmp.write_bytes(self.encode(state, records))
        tmp.replace(self.root / ".journal")

    def edit(self, step, marker):
        if not 1 <= step <= 23:
            raise ValueError("invalid edit sequence")
        self.publish(1, [])
        state = 0
        edits = [((6, 0), (0, 0), (0, 0), (7, 11))[(step - 1) % 4]]
        if step == 17:
            self.head += 1  # Drop a generation.
        elif step in (18, 22, 23):
            edits = [(6, 0), (1, 1)]
        elif step == 19:
            package = self.root / "pkg2"
            replacement = self.root / "new"
            shutil.copytree(package, replacement)
            (replacement / "part2").write_bytes(part(2, 2, step))
            package.rename(self.root / "old")
            replacement.rename(package)
            state = 2
            edits = []
            self.head += 1
        elif step == 20:
            edits = [(group, 1) for group in range(5)]
        records = []
        for group, index in edits:
            target = self.root / f"pkg{group}/part{index}"
            tmp = target.with_suffix(".tmp")
            tmp.write_bytes(part(group, index, step))
            tmp.replace(target)
            self.head += 1
            records.append((self.head, group * 13 + index))
        if len(records) > 4:
            state, records = 3, records[-4:]
        if step == 18:
            records.reverse()
        self.publish(state, records)
        if os.pwrite(marker.fileno(), bytes([step]), 0) != 1:
            raise RuntimeError("short marker write")


def collect(proc, journal, marker):
    resident = []
    staging = None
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
            if "mirror_resident=" in line:
                resident.append(int(line.split("mirror_resident=")[1]))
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
                journal.edit(step, marker)
            elif event == "staging":
                staging = cpu
            elif event.startswith("staged "):
                counters.update(stage_ms=int(event.split()[1]) / 1e6,
                                stage_cpu_ms=(cpu[0] - staging[0]) / 1e6,
                                stage_requests=cpu[2] - staging[2],
                                resident_delta=resident[1] - resident[0])
            elif event == "verified":
                verified = True
            elif event in ("begin", "idle", "end"):
                if event != ("begin", "idle", "end")[len(phase)]:
                    raise RuntimeError("out of order CPU markers")
                phase.append(cpu)
            else:
                result = re.fullmatch(
                    r"result (local|shared|mirror) (\d+) ns=(\d+) files=(\d+) bytes=(\d+) "
                    r"rebuilt=(\d+) sync=(\d+) records=(\d+)",
                    event)
                if not result or int(result[2]) != step:
                    raise RuntimeError("unexpected build report")
                key = (result[1], step)
                readers = 2 if step % 4 == 3 else 1
                mirrored = result[1] == "mirror"
                changed = 65536 if step % 4 == 0 else 128
                rebuilt = 8 if step % 4 in (2, 3) else 1
                files, size = 104, INPUT_BYTES
                if mirrored and rebuilt == 1:
                    files, size = 13, 1 + 11 * 128 + changed
                expected = (files, size, rebuilt, changed if mirrored else 0, 2 if mirrored else 0)
                if key in rows or tuple(map(int, result.groups()[3:])) != expected:
                    raise RuntimeError(f"incorrect incremental work {event}")
                transferred = changed + 52 if mirrored else 0
                if result[1] == "shared":
                    transferred = INPUT_BYTES * readers
                (begin, _, first), (idle, start_ns, last), (end, end_ns, _) = phase
                if end_ns - start_ns < 49_000_000:
                    raise RuntimeError("short idle interval")
                if result[1] == "shared" and last - first < 104 * readers:
                    raise RuntimeError("missing shared reads")
                if not begin <= idle <= end:
                    raise RuntimeError("invalid CPU samples")
                rows[key] = dict(ms=int(result[3]) / 1e6, active_ms=(idle - begin) / 1e6,
                                 idle_ms=(end - idle) / 1e6, requests=last - first, files=files + 104 * (readers - 1),
                                 bytes=size + INPUT_BYTES * (readers - 1), transferred=transferred)
                phase.clear()
            cpu = None
        if proc.wait() or not verified or not released or step != 23 or len(rows) != 48:
            raise RuntimeError("incomplete benchmark")
        if len(resident) != 2 or "stage_ms" not in counters:
            raise RuntimeError("missing stage samples")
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
        journal = Journal(root)
        args = [probe, root, image, MODES[mode], "0"]
        with (root / ".step").open("r+b") as marker, subprocess.Popen(
                args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
            deadline = threading.Timer(40, proc.kill)
            deadline.start()
            try:
                return collect(proc, journal, marker)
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
                policy = mode if mount == "shared" else ("local" if mount == "local" else "mirror-" + mode)
                samples[policy, CASES[(step - 1) % 4]].append(row)
    for (mode, case), rows in sorted(samples.items()):
        latency = sorted(r["ms"] for r in rows)
        stats = {k: round(median(r[k] for r in rows), 4) for k in rows[0]}
        stats["p95_ms"] = round(latency[math.ceil(0.95 * len(rows)) - 1], 4)
        print(json.dumps(dict(mode=mode, case=case, samples=len(rows), **stats)))


if __name__ == "__main__":
    main(*sys.argv[1:])
