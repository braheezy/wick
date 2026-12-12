"""Run matched Wick output trials with a single signed guest and a disposable tree."""

import json
from math import ceil
from pathlib import Path
import re
from statistics import median
import subprocess
import sys
import tempfile

from cache_bench import seed_hash, source_state


def replay(probe, seed, kernel, root, port):
    child = subprocess.run([probe, root, seed, kernel, port], timeout=60, text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if child.returncode:
        sys.stderr.write(child.stdout)
        child.check_returncode()
    boots = child.stdout.split("VM resources released")
    if len(boots) != 3:
        raise RuntimeError("missing clean shutdown")
    for boot, log in enumerate(boots[:2]):
        sample = re.findall(
            rf"bulk port={port} bytes=(\d+) ns=(\d+) cpu_ns=(\d+) first_ns=(\d+) cancel_ns=(\d+)",
            log)
        counters = re.findall(r"bulk exits=(\d+) resident_bytes=(\d+)", log)
        shutdown = re.findall(r"bulk shutdown_ns=(\d+)", log)
        delays = re.findall(r"bulk cancellations_ns=(\d+),(\d+)", log)
        progress = re.findall(r"bulk progress=(\d+) overflow=0\b", log)
        mmio = re.findall(r"bulk mmio=(\w+) addr=0x([a-f0-9]+) reads=(\d+) writes=(\d+)", log)
        if not len(progress) == len(delays) == 1 or not mmio:
            raise RuntimeError("missing exit attribution or cancellation samples")
        if not len(sample) == len(counters) == len(shutdown) == 1:
            raise RuntimeError("missing or duplicate bulk measurement")
        size, ns, cpu, first, cancel = map(int, sample[0])
        exits, ram = map(int, counters[0])
        latency = list(map(int, delays[0]))
        if max(latency) != cancel or min(latency) <= 0:
            raise RuntimeError("invalid cancellation times")
        if sum(int(r) + int(w) for _, _, r, w in mmio) + int(progress[0]) != exits:
            raise RuntimeError("exit counters do not balance")
        if size != 16 * 2**20 or min(ns, cpu, first, cancel, exits, ram) <= 0:
            raise RuntimeError("invalid delivery measurement")
        yield dict(cancellations_us=[x / 1000 for x in latency], mmio=mmio,
                   progress=int(progress[0]), port=port, boot=boot,
                   mib_s=size * 1e9 / ns / 2**20, first_us=first / 1000,
                   cancel_us=cancel / 1000, shutdown_us=int(shutdown[0]) / 1000,
                   cpu_ms=cpu / 1e6, resident_mib=ram / 2**20, exits_mib=exits * 2**20 / size)


def main(probe, seed, kernel):
    original = seed_hash(seed)
    modes = ("shared", "coalesced", "ring", "separate")
    rows = []
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / "pkg0").mkdir()
        (root / "pkg0/mod0.zig").write_bytes(b"pub const value: u32 = 3;\n")
        before = source_state(root)
        for pair in range(6):
            offset = pair // 2
            order = modes[offset:] + modes[:offset]
            for port in order if pair % 2 == 0 else reversed(order):
                for row in replay(probe, seed, kernel, root, port):
                    rows.append(row)
                    print(json.dumps(row), flush=True)
                if seed_hash(seed) != original or source_state(root) != before:
                    raise RuntimeError("fixture changed")
    for mode in modes:
        group = [r for r in rows if r["port"] == mode]
        metrics = group[0].keys() - {"port", "boot", "mmio", "cancellations_us"}
        values = {k: median(r[k] for r in group) for k in sorted(metrics)}
        samples = sorted(x for row in group for x in row["cancellations_us"])
        print(json.dumps(dict(port=mode, medians=values,
                              cancel_p95_us=samples[ceil(0.95 * len(samples)) - 1])))


if __name__ == "__main__":
    main(*map(Path, sys.argv[1:]))
