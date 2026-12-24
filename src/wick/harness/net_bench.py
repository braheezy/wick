"""Compare UDP echo or proxied HTTP with guest loopback."""

import json
from pathlib import Path
import re
from statistics import median
import subprocess
import sys
import tempfile

from cache_bench import seed_hash, source_state


def memory_samples(log, mode):
    cycles = re.findall(
        r"balloon cycle=(\d+) before=(\d+) idle=(\d+) restored=(\d+) replaced=(\d+) "
        r"reclaim_ns=(\d+) deflate_ns=(\d+) touch_ns=(\d+)", log)
    startup = re.findall(r"wick startup_ns=(\d+)", log)
    cache = re.findall(r"tree cache (\w+) total_ns=(\d+)", log)
    if len(cycles) != 4 or len(startup) != 5 or [op for op, _ in cache] != [
            "cold", "hit", "hit", "hit", "full"]:
        raise RuntimeError("incomplete pressure or storage replay")
    for boot in range(2):
        result = {}
        for offset, prefix in enumerate(("first", "warm")):
            cycle, before, idle, restored, replaced, reclaim, deflate, touch = map(
                int, cycles[2 * boot + offset])
            if cycle != offset + 1 or replaced > 64 * 2**20:
                raise RuntimeError("invalid balloon accounting")
            if mode == "window-baseline":
                if replaced or reclaim or deflate or before != idle:
                    raise RuntimeError("baseline reclaimed pages")
            elif not (replaced and reclaim and deflate and idle < min(before, restored)):
                raise RuntimeError("guest RAM did not leave and regain residency")
            i = 2 * boot + offset
            # Wick table.v1 includes two digests and 65,536 u32 values.
            result.update({f"{prefix}_{key}": value for key, value in dict(
                before_mib=before / 2**20, idle_mib=idle / 2**20,
                restored_mib=restored / 2**20, saved_mib=(before - idle) / 2**20,
                reclaim_ms=reclaim / 1e6, deflate_ms=deflate / 1e6,
                touch_ms=touch / 1e6, startup_ms=int(startup[i]) / 1e6,
                cache_mib_s=(64 + 65536 * 4) * 1e9 / int(cache[i][1]) / 2**20).items()})
        yield result


def replay(probe, seed, kernel, root, mode, memory=False):
    command = [probe, root, seed, kernel]
    if mode == "LOC":
        command.append("loopback")
    http = mode not in ("NET", "LOC")
    if http:
        command.append(mode)
    child = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, timeout=60)
    log = child.stdout
    if child.returncode:
        sys.stderr.write(log)
        child.check_returncode()
    samples = re.findall(
        rf"tree net {mode} rounds=(\d+) payload=(\d+) elapsed_ns=(\d+) overlap=(\d+)", log)
    if http:
        tag = "WIN" if mode.startswith("window-") else "TCP" if mode == "guest-tcp" else "GET"
        samples = re.findall(
            rf"tree http {tag} small_ns=(\d+) bulk_ns=(\d+) overlap=(\d+)", log)
    cpu = re.findall(r"net container_cpu_ns=(\d+)", log)
    devices = re.findall(r"net udp=(.*)", log)
    if (len(samples), len(cpu), len(devices), log.count("VM resources released")) != (2, 2, 2, 2):
        raise RuntimeError("missing network run or VM shutdown")
    memory_rows = list(memory_samples(log, mode)) if memory else [{}, {}]
    for phase, sample, ns, counters, extra in zip(("cold", "restart"), samples, cpu, devices, memory_rows):
        stats = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", "udp=" + counters)}
        if http:
            small, elapsed, overlap = map(int, sample)
            if stats["drops"] != stats["ipv6"]:
                raise RuntimeError(f"unexpected drops {stats}")
            if mode == "guest-tcp" and stats["tx"] or mode != "guest-tcp" and stats["udp"] < 1025:
                raise RuntimeError(f"unexpected HTTP path {stats}")
            yield dict(mode=mode, phase=phase, small_us=small / 1000,
                       mib_per_s=1e9 / elapsed, container_cpu_ms=int(ns) / 1e6,
                       overlap=overlap, **stats, **extra)
            continue
        rounds, payload, elapsed, overlap = map(int, sample)
        expected = rounds if mode == "NET" else 0
        if stats["udp"] != expected or stats["drops"] != stats["ipv6"]:
            raise RuntimeError(f"unexpected device traffic {stats}")
        yield dict(mode=mode, phase=phase, mean_rtt_us=elapsed / rounds / 1000,
                   mib_per_s=rounds * payload * 1e9 / elapsed / 2**20,
                   container_cpu_ms=int(ns) / 1e6, overlap=overlap, **stats)


def main(probe, seed, kernel, backend=None):
    modes = {
        None: ("NET", "LOC"),
        "balloon": ("window-baseline", "window-pair"),
        "host-pair": ("host-pair", "guest-tcp"),
        "host-tcp": ("host-tcp", "guest-tcp"),
        "window-pair": ("host-pair", "window-pair", "NET"),
        "window-tcp": ("host-tcp", "window-tcp", "NET"),
    }[backend]
    original = seed_hash(seed)
    rows = []
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        (root / "pkg0").mkdir()
        (root / "pkg0/mod0.zig").write_bytes(b"pub const value: u32 = 3;\n")
        before = source_state(root)
        for pair in range(6):
            for mode in (modes if pair % 2 == 0 else reversed(modes)):
                for row in replay(probe, seed, kernel, root, mode, backend == "balloon"):
                    print(json.dumps(dict(pair=pair, **row)), flush=True)
                    rows.append(row)
                if seed_hash(seed) != original or source_state(root) != before:
                    raise RuntimeError("source or seed changed")
    for mode in modes:
        for phase in ("cold", "restart"):
            group = [r for r in rows if (r["mode"], r["phase"]) == (mode, phase)]
            if not any(r["overlap"] for r in group):
                raise RuntimeError("no replies observed during cache work")
            values = {key: median(r[key] for r in group)
                      for key in group[0] if key not in ("mode", "phase")}
            print(json.dumps(dict(mode=mode, phase=phase, medians=values)))


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]), *sys.argv[3:])
