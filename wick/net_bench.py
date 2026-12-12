"""Compare the local Ethernet peer with a guest UDP echo socket."""

import json
from pathlib import Path
import re
from statistics import median
import subprocess
import sys
import tempfile

from cache_bench import seed_hash, source_state


def replay(probe, seed, kernel, root, mode):
    command = [probe, root, seed, kernel]
    if mode == "LOC":
        command.append("loopback")
    child = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, timeout=60)
    log = child.stdout
    if child.returncode:
        sys.stderr.write(log)
        child.check_returncode()
    samples = re.findall(
        rf"tree net {mode} rounds=(\d+) payload=(\d+) elapsed_ns=(\d+) overlap=(\d+)", log)
    cpu = re.findall(r"net container_cpu_ns=(\d+)", log)
    devices = re.findall(r"net udp=(.*)", log)
    if (len(samples), len(cpu), len(devices), log.count("VM resources released")) != (2, 2, 2, 2):
        raise RuntimeError("missing network run or VM shutdown")
    for phase, sample, ns, counters in zip(("cold", "restart"), samples, cpu, devices):
        rounds, payload, elapsed, overlap = map(int, sample)
        stats = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", "udp=" + counters)}
        expected = rounds if mode == "NET" else 0
        if stats["udp"] != expected or stats["drops"] != stats["ipv6"]:
            raise RuntimeError(f"unexpected device traffic {stats}")
        yield dict(mode=mode, phase=phase, mean_rtt_us=elapsed / rounds / 1000,
                   mib_per_s=rounds * payload * 1e9 / elapsed / 2**20,
                   container_cpu_ms=int(ns) / 1e6, overlap=overlap, **stats)


def main(probe, seed, kernel):
    original = seed_hash(seed)
    rows = []
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        (root / "pkg0").mkdir()
        (root / "pkg0/mod0.zig").write_bytes(b"pub const value: u32 = 3;\n")
        before = source_state(root)
        for pair in range(6):
            for mode in (("NET", "LOC") if pair % 2 == 0 else ("LOC", "NET")):
                for row in replay(probe, seed, kernel, root, mode):
                    print(json.dumps(dict(pair=pair, **row)), flush=True)
                    rows.append(row)
                if seed_hash(seed) != original or source_state(root) != before:
                    raise RuntimeError("source or seed changed")
    for mode in ("NET", "LOC"):
        for phase in ("cold", "restart"):
            group = [r for r in rows if (r["mode"], r["phase"]) == (mode, phase)]
            if not any(r["overlap"] for r in group):
                raise RuntimeError("no replies observed during cache work")
            values = {key: median(r[key] for r in group)
                      for key in group[0] if key not in ("mode", "phase")}
            print(json.dumps(dict(mode=mode, phase=phase, medians=values)))


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]), sys.argv[3])
