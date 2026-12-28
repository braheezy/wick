"""Launch, fork and storage probes with a fresh HOME and one engine at a time."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time

from lifecycle_bench import attached
from parity_bench import Bench, SAMPLES, WARMUPS, measure_refills, slow_tail
from site_bench import engine


@contextmanager
def kiri_hvf(home, log):
    # Kiri v0.3.4 crates/kiri-vmm/src/apple.rs Vm::start and hvf/mod.rs
    # enabled_by_env. The daemon reads the switch, not the Docker client.
    path = home / ".kiri/run/docker.sock"
    path.parent.mkdir(parents=True)
    env = dict(PATH=os.environ["PATH"], HOME=str(home), KIRI_DATA_DIR=str(home / "data"),
               KIRI_SOCKET=str(path), KIRI_VMM="hvf", KIRI_MEMORY_MIB="8192", KIRI_CPUS="2")
    with log.open("x") as stream:
        proc = subprocess.Popen(["kiri", "daemon"], env=env, stdout=stream, stderr=stream)
        try:
            for _ in range(200):
                if proc.poll() is not None:
                    raise RuntimeError(f"Kiri exited, see {log}")
                if path.is_socket():
                    break
                time.sleep(.1)
            else:
                raise TimeoutError("Kiri socket missing")
            subprocess.run(["kiri", "engine", "start"], env=env, check=True, timeout=120)
            try:
                yield str(path), None
            finally:
                subprocess.run(["kiri", "engine", "stop"], env=env, check=True, timeout=60)
        finally:
            proc.terminate()
            try:
                proc.wait(15)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def paced(bench):
    # A tight API loop can miss synchronization costs between CLI launches.
    for delay_ms in (0, 20):
        samples = []
        for i in range(-WARMUPS, SAMPLES):
            if delay_ms:
                time.sleep(delay_ms / 1000)
            phases = attached(bench)
            if i >= 0:
                ms = phases["completion"] / 1e6
                samples.append(ms)
                bench.emit(name="completion", delay_ms=delay_ms, sample=i, unit="ms",
                           value=ms, phases_ns=phases)
        print("completion", delay_ms, "ms gap", statistics.median(samples), slow_tail(samples, "ms"))


def direct_volume(bench):
    # Bypass the guest page cache. O_DIRECT does not bypass the Mac file cache.
    with bench.service(bench.holder, "--network", "none", "-v", bench.prefix + ":/d",
                       "alpine", "sleep", "300"):
        def execute(command):
            return bench.cli("exec", bench.holder, "sh", "-ec", command)

        execute("dd if=/dev/urandom of=/d/seed bs=1M count=16 conv=fsync; "
                "sha256sum /d/seed >/d/expected; dd if=/d/seed of=/d/copy bs=513; "
                "cmp /d/seed /d/copy; "
                "dd if=/d/seed of=/d/direct bs=1M iflag=direct oflag=direct conv=fsync; "
                "cmp /d/seed /d/direct")
        write = "dd if=/dev/zero of=/d/f bs=1M count=256 conv=fsync"
        read = "dd if=/d/f of=/dev/null bs=1M count=256 iflag=direct"
        if not bench.measure("disk.sync", lambda: execute(write), "MiB/s", 256):
            raise RuntimeError("Could not populate the volume")
        execute('test "$(stat -c %s /d/f)" = 268435456')
        bench.measure("disk.direct.read", lambda: execute(read), "MiB/s", 256)
        bench.measure("disk.direct.write", lambda: execute(write + " oflag=direct"), "MiB/s", 256)
        execute('test "$(stat -c %s /d/f)" = 268435456; sha256sum -c /d/expected')


def workloads(bench):
    bench.measure("cli.run", bench.attached)
    bench.measure("cli.parallel", bench.parallel, "containers/s", 4)
    bench.measure("api.lifecycle", bench.lifecycle)
    if bench.mode == "wick":
        paced(bench)  # Wick's attached probe expects Docker API 1.52.
    with bench.service(bench.holder, "--network", "none", "alpine", "sleep", "300"):
        bench.measure("api.exec", bench.execute, check=bench.inspect)
        script = 'i=0; while [ "$i" -lt 500 ]; do (exit 0); i=$((i+1)); done'
        bench.measure("fork", lambda: bench.cli("exec", bench.holder, "sh", "-ec", script))
    bench.storage("bind", str(bench.project))
    mount = str(bench.project) + ":/d"
    script = 'test "$(stat -c %s /d/f)" = 1073741824; dd if=/d/f of=/dev/null bs=1M 2>/dev/null'
    measure_refills(bench, lambda: bench.cli("run", "--rm", "--network", "none", "-v", mount,
                                             "alpine", "sh", "-ec", script))
    with bench.service(bench.holder, "--network", "none", "-v", mount, "alpine", "sleep", "300"):
        bench.measure("held", lambda: bench.cli("exec", bench.holder, "sh", "-ec", script),
                      "MiB/s", 1024)
    bench.cli("volume", "create", bench.prefix)
    try:
        bench.storage("volume", bench.prefix)
        direct_volume(bench)
    finally:
        bench.cli("volume", "rm", bench.prefix)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--wick", type=Path)
    choice.add_argument("--kiri-hvf", action="store_true")
    args = parser.parse_args()
    name = "kiri" if args.kiri_hvf else "wick"
    log = args.output.with_suffix(".daemon.log")
    with tempfile.TemporaryDirectory(dir=Path.home(), prefix="wb-") as tmp:
        home = Path(tmp)
        (home / "project").mkdir()
        (home / "project").chmod(0o777)
        vm = kiri_hvf(home, log) if args.kiri_hvf else engine(name, home, args.wick.resolve())
        with args.output.open("x") as output, vm as (path, _):
            bench = Bench(name, path, home, output)
            bench.cli("pull", "-q", "alpine", timeout=300)
            bench.attached()
            info = bench.api("GET", "/info")
            if info["NCPU"] != 2 or not 7 * 2**30 <= info["MemTotal"] <= 8 * 2**30:
                raise ValueError("Expected 2 CPUs and 8 GiB configured memory")
            if args.kiri_hvf and "[kiri-vmm/hvf]" not in log.read_text():
                raise RuntimeError("Cannot confirm HVF from the Kiri 0.3.4 daemon log")
            digest = bench.cli("image", "inspect", "alpine", "--format", "{{json .RepoDigests}}")
            bench.emit(name="profile", docker=bench.cli("--version").decode().strip(),
                       cpus=info["NCPU"], memory=info["MemTotal"],
                       image=digest.decode().strip(), engine="kiri-hvf" if args.kiri_hvf else "wick")
            workloads(bench)
    # Bench.measure records per-row failures so later probes can still run.
    with args.output.open() as samples:
        failed = {row["name"] for row in map(json.loads, samples)
                  if row.get("status", "ok") != "ok"}
    if failed:
        raise RuntimeError(f"Incomplete benchmarks in {args.output}: {sorted(failed)}")


if __name__ == "__main__":
    main()
