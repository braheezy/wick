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


def workload(log, boot, elapsed, mmio, mixed):
    result = {}
    idle = re.findall(r"info: idle_ns=\d+ cpu_ns=\d+ resident_bytes=(\d+)", log)
    if idle:
        result["idle_mib"] = int(idle[0]) / 2**20
    if not mixed:
        return result
    reports = re.findall(
        r"wick mixed udp_ns=(\d+) overlap=(\d+) hits=(\d+) cache_ns=(\d+)", log)
    if len(reports) != 2 or log.count("net udp=2048 ") != 1:
        raise RuntimeError("missing mixed workload")
    if not {"block", "fs", "net_or_data"} <= {name for name, _, _, _ in mmio}:
        raise RuntimeError("missing device activity")
    udp, overlap, hits, cache = zip(*(map(int, r) for r in reports))
    if hits != ((15, 16) if boot == 0 else (16, 16)) or min(overlap) == 0:
        raise RuntimeError("cache restart or network overlap failed")
    result.update(udp_mean_us=sum(udp) / 2048 / 1000, overlapping_echoes=sum(overlap),
                  cache_checks_s=32e9 / elapsed, cache_ms=sum(cache) / 1e6)
    return result


POLICIES = ("ring", "ring16", "priority", "large_reads", "adaptive", "interrupt", "blocked",
            "polling", "live", "silent")


def replay(probe, seed, kernel, root, port, mixed, reset):
    if port in ("clients", "connected"):
        import client_bench
        output, trials = client_bench.run(probe, root, seed, kernel, mixed, port == "connected", reset)
        if reset:
            output = output.split("Wick active control reset verified", 1)[1]
    else:
        trials = None
        child = subprocess.run([probe, root, seed, kernel, port], timeout=60, text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if child.returncode:
            sys.stderr.write(child.stdout)
            child.check_returncode()
        output = child.stdout
    boots = output.split("VM resources released")
    if len(boots) != 3:
        raise RuntimeError("missing clean shutdown")
    for boot, log in enumerate(boots[:2]):
        actual = port
        if port in POLICIES or trials:
            choices = re.findall(r"Wick negotiated (ring|coalesced)\b", log)
            if len(choices) != 1:
                raise RuntimeError("missing or duplicate transport negotiation")
            actual = choices[0]
            if port != "ring" and actual != "ring":
                raise RuntimeError("policy requires UIO")
        sample = re.findall(
            rf"bulk port={actual} bytes=(\d+) ns=(\d+) cpu_ns=(\d+) first_ns=(\d+) cancel_ns=(\d+)",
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
        phases = re.findall(r"bulk grant_ns=(\d+) dispatch_ns=(\d+) verify_ns=(\d+)", log)
        timing = re.findall(r"bulk offer_ns=(\d+) snapshot_ns=(\d+)", log)
        if len(phases) != 2 or len(timing) != 1:
            raise RuntimeError("missing phase timings")
        phases = [list(map(int, row)) for row in phases]
        checkpoints = re.findall(r"bulk interrupt id=(\d+) offset=(\d+) target=(\d+)", log)
        expected = {
            "interrupt": [("2", "137", "1"), ("3", "61577", "4")],
            "blocked": [("1", "137", "1"), ("4", "4233", "4")],
        }
        if checkpoints != expected.get(port, []):
            raise RuntimeError("missing or unexpected interruption")
        independent = re.findall(r"bulk independent target=(\d+) bytes=(\d+)", log)
        expected_bytes = {
            "live": [("1", "0"), ("4", "65536")],
            "silent": [("1", "0"), ("4", "4233")],
        }
        if trials:
            if [target for target, _ in independent] != ["1", "4"]:
                raise RuntimeError("unexpected kill targets")
        elif independent != expected_bytes.get(port, []):
            raise RuntimeError(f"unexpected cancellation ordering in {port}: {independent}")
        if list(map(sum, phases)) != latency:
            raise RuntimeError("cancellation phases do not balance")
        offer, snapshot = map(int, timing[0])
        maps = re.findall(r"wick map_ns=(\d+)", log)
        if len(maps) != int(actual == "ring"):
            raise RuntimeError("unexpected mapping count")
        mapping = int(maps[0]) if maps else 0
        if actual == "ring" and min(mapping, offer, snapshot) <= 0:
            raise RuntimeError("missing ring timing")
        steady = {}
        if trials or port == "silent":
            [(total, elapsed)] = re.findall(r"bulk steady_bytes=(\d+) steady_ns=(\d+)", log)
            if int(total) != 2 * (512 - 4) * 16384 or int(elapsed) <= 0:
                raise RuntimeError("invalid steady streaming measurement")
            steady["steady_mib_s"] = int(total) * 1e9 / int(elapsed) / 2**20
        yield dict(**steady, map_us=mapping / 1000, offer_us=offer / 1000, snapshot_us=snapshot / 1000,
                   phases_ns=phases, cancellations_us=[x / 1000 for x in latency], mmio=mmio,
                   progress=int(progress[0]), port=port, selected=actual, boot=boot,
                   mib_s=size * 1e9 / ns / 2**20, first_us=first / 1000,
                   cancel_us=cancel / 1000, shutdown_us=int(shutdown[0]) / 1000,
                   cpu_ms=cpu / 1e6, resident_mib=ram / 2**20, exits_mib=exits * 2**20 / size,
                   **(dict(client_samples_us=[x[0] for x in trials[boot]],
                           client_wait_us=median(x[0] for x in trials[boot]),
                           client_max_us=max(x[0] for x in trials[boot]),
                           client_mib_s=median(x[1] for x in trials[boot])) if trials else {}),
                   **workload(log, boot, ns, mmio, mixed))


def main(probe, seed, kind, suite, recovery, rounds, kernel):
    probe, seed, kernel = map(Path, (probe, seed, kernel))
    mixed = kind == "mixed"
    if kind not in ("mixed", "bulk") or not 1 <= int(rounds) <= 64:
        raise ValueError("expected bulk or mixed and 1 to 64 rounds")
    original = seed_hash(seed)
    modes = ("shared", "coalesced", "ring") + (() if mixed else ("separate",))
    if suite == "all":
        modes = POLICIES
    elif suite == "adaptive":
        modes = ("ring", "adaptive")
    elif suite == "interrupt":
        modes = ("adaptive", "interrupt", "blocked")
    elif suite == "independent":
        modes = ("ring", "polling", "interrupt", "live", "blocked", "silent")
    elif suite in ("clients", "connected"):
        modes = (suite,) if recovery == "reset" else ("silent", suite)
    elif suite != "ports":
        raise ValueError("unknown suite")
    rows = []
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / "pkg0").mkdir()
        (root / "pkg0/mod0.zig").write_bytes(b"pub const value: u32 = 3;\n")
        before = source_state(root)
        for pair in range(int(rounds)):
            offset = (pair // 2) % len(modes)
            order = modes[offset:] + modes[:offset]
            for port in order if pair % 2 == 0 else reversed(order):
                for row in replay(probe, seed, kernel, root, port, mixed, recovery == "reset"):
                    rows.append(row)
                    print(json.dumps(row), flush=True)
                if seed_hash(seed) != original or source_state(root) != before:
                    raise RuntimeError("fixture changed")
    for mode in modes:
        group = [r for r in rows if r["port"] == mode]
        selected = {row["selected"] for row in group}
        if len(selected) != 1:
            raise RuntimeError("transport changed between boots")
        metrics = group[0].keys() - {"port", "selected", "boot", "mmio", "cancellations_us", "phases_ns",
                                     "client_samples_us"}
        values = {k: median(r[k] for r in group) for k in sorted(metrics)}
        for i, name in enumerate(("grant", "dispatch", "verify")):
            values[name + "_us"] = median(p[i] for r in group for p in r["phases_ns"]) / 1000
        client = sorted(x for row in group for x in row.get("client_samples_us", []))
        external = {}
        if client:
            external = dict(client_p50_us=median(client), client_max_us=max(client),
                            client_p95_us=client[ceil(0.95 * len(client)) - 1])
        samples = sorted(x for row in group for x in row["cancellations_us"])
        print(json.dumps(dict(requested=mode, port=selected.pop(), medians=values, **external,
                              cancel_samples=len(samples), cancel_max_us=max(samples),
                              first_max_us=max(row["cancellations_us"][0] for row in group),
                              second_max_us=max(row["cancellations_us"][1] for row in group),
                              cancel_p95_us=samples[ceil(0.95 * len(samples)) - 1],
                              cancel_p99_us=samples[ceil(0.99 * len(samples)) - 1])))


if __name__ == "__main__":
    main(*sys.argv[1:])
