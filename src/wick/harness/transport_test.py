"""Profile the same verified ext4 exec barriers with three payload transports."""
import math
import re
import statistics
import subprocess
import time


def exercise(docker, env, work, files, mode):
    def cli(*args):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=120)
        if result.returncode:
            raise RuntimeError(result)
        return result.stdout if args[0] == "logs" else result.stderr

    cli("run", "-d", "--name", "dev", "-v", f"{work}:/src:ro", "-w", "/src",
        "wick-test", "watch")
    for _ in range(1200):
        if b"watching" in cli("logs", "dev"):
            break
        time.sleep(.03)
    else:
        raise RuntimeError("watcher not ready")
    print("measuring", mode, flush=True)
    width = 100 if len(files) == 100000 else 48
    results = []
    for i in range(63):
        count = (1, 16, 64)[i % 3]
        for j in range(count):
            (work / files[j][0]).write_bytes(bytes([i ^ j]) * 1024)
        started = time.monotonic_ns()
        data = cli("exec", "dev", "check", "verify-edit", str(count), str(i), str(width))
        elapsed = (time.monotonic_ns() - started) // 1000
        fields = data.split()
        if fields[:3] != [b"transport_guest", mode.encode(), str(count).encode()]:
            raise RuntimeError(data)
        results.append((count, *map(int, fields[3:]), elapsed))
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
    return results


def report(samples, log, mode):
    host = re.findall(r"transport_host (\d+) (\d+) (\d+) (\d+)", log)
    if len(host) != len(samples) + 1 or host[0][0] != "0":
        raise RuntimeError(("unexpected publication count", len(host)))
    rows = {1: [], 16: [], 64: []}
    for h, g in zip(host[1:], samples):
        count, scan, digest, stage = map(int, h)
        if count != g[0]:
            raise RuntimeError((h, g))
        header, reads, copy, sync, guest, cli = g[1:]
        rows[count].append((scan, digest, stage, header, reads, copy, sync, guest,
                            scan + digest + stage + guest, cli))
    print("microseconds: scan hash stage header reads copy sync guest combined cli")
    for count, values in rows.items():
        values = values[1:]  # One warmup per width.
        for label in ("median", "p95"):
            def stat(column):
                if label == "median":
                    return round(statistics.median(column))
                return sorted(column)[math.ceil(.95 * len(column)) - 1]
            print(mode, count, label, *map(stat, zip(*values)), flush=True)
