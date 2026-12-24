"""Compare the same external reader and kill boundaries across two cache boots."""

import json
from math import ceil
from pathlib import Path
import re
from statistics import median
import sys
import tempfile

import bulk_bench
import client_bench
from cache_bench import seed_hash, source_state


def scheduled(probe, root, seed, kernel, mixed, pairs, policy):
    output, trials = client_bench.run(probe, root, seed, kernel, mixed, pairs, policy=policy)
    logs = output.split("VM resources released")
    if len(logs) != 3:
        raise RuntimeError("expected two clean shutdowns")
    for boot, (samples, dual) in enumerate(trials):
        log = logs[boot]
        if policy == "stalled":
            parked = set(re.findall(r"park id=(\d+) bytes=(\d+)\n", log))
            if not {("2", "0"), ("5", "4233")} <= parked:
                raise RuntimeError(f"missing stalled victims: {parked}")
        [(polls, poll, drain, handoff, snapshot, cpu)] = re.findall(
            r"schedule polls=(\d+) poll_ns=(\d+) drain_ns=(\d+) handoff_ns=(\d+) "
            r"snapshot_ns=(\d+) cpu_ns=(\d+)", log)
        [resident] = re.findall(r"bulk exits=\d+ resident_bytes=(\d+)", log)
        mmio = re.findall(r"bulk mmio=(\w+) addr=0x([a-f0-9]+) reads=(\d+) writes=(\d+)", log)
        bulk_bench.workload(log, boot, int(cpu), mmio, mixed)
        yield dict(polls=int(polls), poll_ms=int(poll) / 1e6, drain_ms=int(drain) / 1e6,
                   handoff_ms=int(handoff) / 1e6, snapshot_ms=int(snapshot) / 1e6,
                   cpu_ms=int(cpu) / 1e6, resident_mib=int(resident) / 2**20, dual_mib_s=dual,
                   client_samples_us=[x[0] for x in samples],
                   client_mib_s=median(x[1] for x in samples))


def main(probe, seed, mode, workload, rounds, kernel):
    seed = Path(seed)
    rounds = int(rounds)
    if not 1 <= rounds <= 64:
        raise ValueError("expected 1 to 64 rounds")
    pairs, mixed = mode == "connected", workload == "mixed"
    policies = ("bounded", "interruptible", "stalled", "connected" if pairs else "clients")
    results = {policy: [] for policy in policies}
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        (root / "pkg0").mkdir()
        (root / "pkg0/mod0.zig").write_bytes(b"pub const value: u32 = 3;\n")
        before = source_state(root), seed_hash(seed)
        for n in range(rounds):
            for policy in policies if n % 2 == 0 else reversed(policies):
                if policy in ("connected", "clients"):
                    rows = bulk_bench.replay(probe, seed, kernel, root, policy, mixed, False)
                else:
                    rows = scheduled(probe, root, seed, kernel, mixed, pairs, policy)
                for row in rows:
                    results[policy].append(row)
                    print(policy, row["client_mib_s"], row["client_samples_us"], flush=True)
                if before != (source_state(root), seed_hash(seed)):
                    raise RuntimeError("fixture modified")
    for policy, rows in results.items():
        fields = ("client_mib_s", "dual_mib_s", "polls", "poll_ms", "drain_ms",
                  "handoff_ms", "snapshot_ms", "cpu_ms", "resident_mib")
        metrics = {k: round(median(r[k] for r in rows), 3) for k in fields if k in rows[0]}
        if "polls" in rows[0]:
            for boot in range(2):
                # Boot 0 also polls the 34 unused streams reserved for boot 1.
                cost = median(r["poll_ms"] * 1000 / r["polls"] for r in rows[boot::2])
                metrics[f"boot{boot}_poll_us"] = round(cost, 3)
        waits = sorted(x for r in rows for x in r["client_samples_us"])
        print(json.dumps(dict(transport=mode, policy=policy, **metrics, samples=len(waits),
                              p50_us=median(waits),
                              p95_us=waits[ceil(len(waits) * 0.95) - 1], max_us=max(waits))))


if __name__ == "__main__":
    main(*sys.argv[1:])
