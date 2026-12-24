"""Offline Compose scaling on a disposable Wick VM. No ambient Docker socket."""
import csv
import hashlib
import itertools
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time

from architecture_bench import request
import image_fixture

now = time.perf_counter_ns
WIDTHS = (1, 2, 4, 8)
SIZES = (1, 2, 4, 8, 16, 32)


def measure(wick, root, host, samples, csv_file, log):
    store = root / "store"
    ref = (store / "ref-wick-test@latest").read_text()
    manifest = (store / ref.removeprefix("sha256:")).read_bytes()
    env = dict(PATH=os.environ["PATH"], HOME=str(root), DOCKER_HOST=host)
    socket = host.removeprefix("unix://")
    snapshot = request(socket, "GET", "/wick/compose/v1")
    if snapshot["capacity"] != max(SIZES) or snapshot["parallelism"] < max(WIDTHS):
        raise RuntimeError("unexpected pool limits")
    writer = csv.writer(csv_file, lineterminator="\n")
    writer.writerow(["sample", "services", "manifests", "parallel", "cache",
                     "up_ns", "ready_ns", "keep_ns", "down_ns"])
    rows = {}
    serial = itertools.count()
    whitespace = bytes.maketrans(b"01", b" \t")
    print("Base manifest", ref, flush=True)

    def compose(width, *args):
        return subprocess.check_output([wick, "compose", "--parallel", str(width), *args],
                                       env=env, cwd=root, text=True, timeout=60)

    def ready(count):
        # Engine v1.52 ContainerLogs. Each PID 1 emits exactly one stdout
        # record after checking the layers and installing its TERM handler.
        pending = set(range(count))
        deadline = now() + 15_000_000_000
        while pending and now() < deadline:
            for i in sorted(pending):
                route = f"/containers/scale-s{i}-1/logs?stdout=1"
                data = request(socket, "GET", route, raw=True)
                if data == b"\x01\x00\x00\x00\x00\x00\x00\x06ready\n":
                    pending.remove(i)
            if pending:
                time.sleep(0.001)
        if pending:
            raise RuntimeError(("missing guest readiness", pending))

    def trial(sample, count, distinct, width):
        # Same verified local layers for every width. Fresh JSON whitespace
        # forces a real manifest miss without varying compressed layer cost.
        images = []
        for i in range(distinct):
            suffix = f"{next(serial):032b}".encode().translate(whitespace)
            data = manifest + suffix
            digest = hashlib.sha256(data).hexdigest()
            (store / digest).write_bytes(data)
            name = f"local{i}"
            (store / f"ref-{name}@latest").write_text("sha256:" + digest)
            images.append(name)
        services = {f"s{i}": dict(image=images[i % distinct], command=["scale"],
                                  network_mode="none") for i in range(count)}
        (root / "compose.yaml").write_text(json.dumps(dict(name="scale", services=services)))
        for cache in ("cold", "warm"):
            log.seek(0, os.SEEK_END)
            start = now()
            result = compose(width, "up", "-d")
            up = now() - start
            if result.count("start ") != count:
                raise RuntimeError(result)
            ready(count)
            observed = now() - start
            begin = now()
            result = compose(width, "up", "-d")
            keep = now() - begin
            if result.count("keep ") != count:
                raise RuntimeError(result)
            begin = now()
            result = compose(width, "down")
            down = now() - begin
            if result.count("remove ") != count or request(socket, "GET", "/containers/json?all=1"):
                raise RuntimeError(("incomplete teardown", result))
            prepared = log.read().count(b"info: prepared base slot=")
            expected = distinct if cache == "cold" else 0
            if prepared != expected:
                raise RuntimeError(("unexpected archive builds", prepared, expected))
            if sample >= 0:
                values = (up, observed, keep, down)
                key = (count, distinct, width, cache)
                writer.writerow((sample, *key, *values))
                rows.setdefault(key, []).append(values)
                csv_file.flush()

    trial(-1, 4, 4, 4)
    for sample in range(samples):
        for count in SIZES if sample % 2 == 0 else reversed(SIZES):
            trial(sample, count, 1, 1)
            if count == 1:
                continue
            widths = [w for w in WIDTHS if w <= count]
            shift = sample % len(widths)
            for width in widths[shift:] + widths[:shift]:
                trial(sample, count, count, width)
        print(f"Completed round {sample + 1}/{samples}", flush=True)
    print("services manifests parallel cache | median ms: up ready keep down")
    for key, timings in sorted(rows.items()):
        print(*key, "|", *(round(statistics.median(v) / 1e6, 2) for v in zip(*timings)))


def main(probe, wick, program, staging, kernel, output, rounds="4"):
    samples = int(rounds)
    if not 1 <= samples <= 32:
        raise ValueError("expected 1 to 32 rounds")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, \
            tempfile.TemporaryDirectory(dir=staging) as stage:
        root = Path(tmp)
        store = root / "store"
        store.mkdir()
        image_fixture.seed(store, program, copyup=True)
        log = root / "vm.log"
        args = [probe, stage, kernel, "slots=32", f"store={store}"]
        with open(output, "x", newline="") as stream, log.open("w") as out, \
                subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT) as vm:
            try:
                for _ in range(200):
                    text = log.read_text(errors="replace")
                    if "DOCKER_HOST=unix://" in text:
                        host = text.split("DOCKER_HOST=")[1].splitlines()[0].strip()
                        break
                    if vm.poll() is not None:
                        raise RuntimeError("VM exited during boot")
                    time.sleep(0.05)
                else:
                    raise TimeoutError("VM startup")
                with log.open("rb") as reader:
                    measure(str(Path(wick).resolve()), root, host, samples, stream, reader)
                vm.terminate()
                status = vm.wait(timeout=15)
                text = log.read_text(errors="replace")
                if status or "VM resources released" not in text:
                    raise RuntimeError("shutdown failed")
                for line in text.splitlines():
                    if "guest online_cpus=" in line:
                        print(line)
                if any(Path(stage).iterdir()):
                    raise RuntimeError("staging files survived shutdown")
            except BaseException:
                if vm.poll() is None:
                    vm.terminate()
                    try:
                        vm.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        vm.kill()
                        vm.wait()
                print(log.read_text(errors="replace")[-1600:], file=sys.stderr)
                raise


if __name__ == "__main__":
    main(*sys.argv[1:])
