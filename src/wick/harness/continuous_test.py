"""Observe directory inotify through logs. No exec or bind lookup drives a sample."""
from concurrent.futures import ThreadPoolExecutor
import math
import os
import re
import statistics
import subprocess
import time

from architecture_bench import request
from replica_test import measure


def exercise(vm, docker, env, work, large):
    path = env["DOCKER_HOST"].removeprefix("unix://")
    save = work / "save"
    temp = work / ".save.tmp"

    def cli(*args, fails=False):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=120)
        if bool(result.returncode) != fails:
            raise RuntimeError(result)
        return result.stdout

    def observe(value):
        started = time.monotonic()
        deadline = started + (90 if large else 10)
        while time.monotonic() < deadline:
            logs = request(path, "GET", "/containers/dev/logs?stdout=1&stderr=1", raw=True)
            if value in logs:
                return
            time.sleep(.01 if time.monotonic() - started > .5 else (.002 if large else .0005))
        raise RuntimeError((value, logs[-256:]))

    def start():
        cli("run", "-d", "--name", "dev", "-v", f"{work}:/src:ro", "-w", "/src",
            "wick-test", "watch")
        observe(b"watching\n")

    def replace(value):
        temp.write_bytes(value)
        temp.replace(save)

    if not large:
        cli("run", "-d", "--name", "peer", "wick-test", "service")
    start()
    print("watching", flush=True)
    saves = []
    for atomic in (False, True):
        samples = []
        for i in range(20):
            value = f"save-{int(atomic)}-{i:02d}\n".encode()
            begin = time.time_ns()
            started = time.monotonic_ns()
            if atomic:
                replace(value)
            else:
                save.write_bytes(value)
            observe(value)
            samples.append((time.monotonic_ns() - started) / 1e6)
            saves.append((atomic, begin, time.time_ns()))
        print("atomic" if atomic else "in-place", "first ms", round(samples[0], 3),
              "max ms", round(max(samples), 3), "n", len(samples), "median ms",
              round(statistics.median(samples), 3), "p95 ms",
              round(sorted(samples)[math.ceil(.95 * len(samples)) - 1], 3), flush=True)

    measure(vm.pid, "continuous idle")
    save.rename(work / "moved")
    observe(b"missing\n")
    (work / "moved").unlink()
    save.write_bytes(b"recreated\n")
    observe(b"recreated\n")
    stamp = save.stat()
    save.write_bytes(b"preserved\n")
    os.utime(save, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    observe(b"preserved\n")
    for i in range(64):
        replace(f"burst-{i}\n".encode())
    observe(b"burst-63\n")
    replace(b"barrier\n")
    if cli("exec", "dev", "check", "read-save") != b"barrier\n":
        raise RuntimeError("stale exec")
    with ThreadPoolExecutor(1) as pool:
        held = pool.submit(cli, "exec", "dev", "check", "hold")
        time.sleep(.25)
        replace(b"concurrent\n")
        observe(b"concurrent\n")
        if held.done():
            raise RuntimeError("refresh blocked on exec")
        held.result()
    if not large:
        # The invalid generation must never be applied or let exec proceed.
        save.unlink()
        save.symlink_to("../disk.ext4")
        cli("exec", "dev", "check", "read-save", fails=True)
        if cli("exec", "peer", "check", "policy") != b"restricted\n":
            raise RuntimeError("sibling stalled")
        replace(b"repaired\n")
        observe(b"repaired\n")
        cli("stop", "-t", "0", "peer")
        cli("rm", "peer")
    replace(b"retiring\n")
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
    start()
    replace(b"restarted\n")
    observe(b"restarted\n")
    replace(b"shutdown\n")
    print("verified rename, recreation, restored mtime, burst, exec and restart", flush=True)
    return saves


def report(saves, log):
    events = [(phase, int(ns)) for phase, ns in re.findall(r"follow_trace (\w+) (\d+)", log)]
    print(re.search(r"workspace vnode=\d+", log)[0], flush=True)
    for atomic in (False, True):
        rows = []
        for kind, begin, end in saves:
            if kind != atomic:
                continue
            stamps = [begin]
            for name in ("hint", "worker", "published", "dispatch", "output"):
                value = next((ns for phase, ns in events
                              if phase == name and stamps[-1] <= ns <= end), None)
                if value is None:
                    break
                stamps.append(value)
            if len(stamps) == 6:
                stamps.append(end)
                rows.append([(b - a) / 1e6 for a, b in zip(stamps, stamps[1:])])
        if not rows:
            print("no isolated follow traces", flush=True)
            continue
        print("atomic" if atomic else "in-place", "traced", len(rows),
              "median ms save-to-hint, queue, publication, wait, dispatch-to-output, log poll",
              *[round(statistics.median(col), 3) for col in zip(*rows)], flush=True)
