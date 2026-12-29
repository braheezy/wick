"""Launch, fork and storage probes with a fresh HOME and one engine at a time."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import mmap
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import time

from guest_log import check_guest_log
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


def guest_read_times(output, name, count):
    # Alpine BusyBox dd reports the transfer time inside the guest. Check
    # every byte count since a short read at EOF can still exit successfully.
    times = re.findall(rb"^1073741824 bytes .* copied, ([0-9.]+) seconds,", output, re.M)
    if len(times) != count:
        raise ValueError(f"{name}: expected {count} full 1 GiB transfers, got {len(times)}")
    ms = [1000 * float(t) for t in times]
    if min(ms) <= 0:
        raise ValueError(f"{name}: invalid guest timer")
    return ms


def guest_reads(bench, name, source):
    count = SAMPLES + WARMUPS
    cmd = (f"for i in $(seq 1 {count}); do "
           f"dd if={source} of=/dev/null bs=1M count=1024 2>&1; done")
    output = bench.cli("exec", bench.holder, "sh", "-ec", cmd)
    ms = guest_read_times(output, name, count)
    for i, value in enumerate(ms, -WARMUPS):
        bench.emit(name=name, sample=i, unit="ms", value=value, warmup=i < 0)
    print(name, "ms", SAMPLES, round(statistics.median(ms[WARMUPS:]), 3),
          round(slow_tail(ms[WARMUPS:], "ms"), 3), flush=True)


def bind_freshness(bench):
    """Check live mapped edits in one container, outside any timed workload."""
    mib = 1 << 20
    fixture = bench.project / "mapped"
    fixture.write_bytes(bytes(range(256)) * (64 * mib // 256))
    launch = ("--network", "none", "-v", f"{bench.project}:/d:ro", "alpine")
    read = "set -o pipefail; dd if=/d/mapped bs=1M 2>/dev/null | sha256sum"

    def check(label, delay):
        time.sleep(delay)
        expected = hashlib.sha256(fixture.read_bytes()).hexdigest()
        output = bench.cli("exec", bench.holder, "sh", "-ec", read)
        actual = output.split()[0].decode()
        status = "ok" if actual == expected else "mismatch"
        bench.emit(name="bind.freshness." + label, status=status, delay_s=delay,
                   expected=expected, actual=actual)
        print(label, status, flush=True)

    with bench.service(bench.holder, *launch, "sleep", "180"):
        with fixture.open("r+b") as stream:
            with mmap.mmap(stream.fileno(), 0) as view:
                # Dirty both pages before priming, so subsequent stores
                # need not change timestamps or produce another event.
                offsets = (0, len(view) - 1)
                for offset in offsets:
                    view[offset] ^= 1
                check("prime", 0)
                for offset, label in zip(offsets, ("first", "last")):
                    view[offset] ^= 2
                    check(label, 1.1)
                check("wait", 5)
                view.flush()
                check("flush", 1.1)
            check("unmap", 1.1)
            if os.pwrite(stream.fileno(), b"Wick", 32 * mib) != 4:
                raise RuntimeError("Incomplete host write")
            check("pwrite", 1.1)
        check("close", 1.1)


def bind_refills(bench):
    """Separate reads after idle from immediate repeats and CLI launch time."""
    fixture = bench.project / "f"
    block = bytearray(bytes(range(256)) * 4096)
    digest = hashlib.sha256()
    with fixture.open("xb") as output:
        for i in range(1024):
            block[:8] = i.to_bytes(8, "little")
            output.write(block)
            digest.update(block)
        output.flush()
        os.fsync(output.fileno())
    launch = ("--network", "none", "-v", f"{bench.project}:/d:ro", "alpine")
    read = "dd if=/d/f of=/dev/null bs=1M 2>&1"
    check = f'echo "{digest.hexdigest()}  /d/f" | sha256sum -c - >/dev/null'
    pairs = 6
    # Keep the sleep and both guest timers inside one exec. A second CLI
    # invocation can add enough delay to obscure a quick cache hit.
    script = (f"{check}; for i in $(seq {pairs}); do sleep 1.1; "
              f"{read}; {read}; done; {check}")
    with bench.service(bench.holder, *launch, "sleep", "300"):
        output = bench.cli("exec", bench.holder, "sh", "-ec", script)
    times = guest_read_times(output, "bind refills", 2 * pairs)
    for index, label in enumerate(("after_idle", "repeat")):
        values = times[index::2]
        for i, value in enumerate(values):
            bench.emit(name="bind." + label, sample=i, unit="ms", value=value)
        print(label, "median ms", round(statistics.median(values), 3), flush=True)

    def run():
        log = bench.cli("run", "--rm", *launch, "sh", "-ec", read)
        guest_read_times(log, "bind launch", 1)

    for _ in range(WARMUPS):
        run()
    measure_refills(bench, run)


def read_path(bench, kind, source):
    launch = ("--network", "none", "-v", source + ":/d", "alpine")
    read = ('test "$(stat -c %s /d/f)" = 1073741824; '
            'dd if=/d/f of=/dev/null bs=1M 2>/dev/null')
    with bench.service(bench.holder, *launch, "sleep", "300"):
        def execute(cmd):
            return bench.cli("exec", bench.holder, "sh", "-ec", cmd)

        execute('dd if=/dev/zero of=/d/f bs=1M count=1024 conv=fsync; '
                'test "$(stat -c %s /d/f)" = 1073741824')
        if kind == "volume":
            guest_reads(bench, "zero.guest", "/dev/zero")
        elif (bench.project / "f").stat().st_size != 1024**3:
            raise ValueError("Bind write did not reach the host")
        guest_reads(bench, kind + ".guest", "/d/f")
        bench.measure(kind + ".exec.empty", lambda: execute("true"))
        bench.measure(kind + ".exec.read", lambda: execute(read))

    def run(cmd):
        return bench.cli("run", "--rm", *launch, "sh", "-ec", cmd)

    bench.measure(kind + ".run.empty", lambda: run("true"))
    bench.measure(kind + ".run.read", lambda: run(read))


def volume_cache(bench, probe):
    with bench.service(bench.holder, "--network", "none", "-v", bench.prefix + ":/d",
                       "alpine", "sleep", "300"):
        bench.cli("exec", "-i", bench.holder, "sh", "-ec",
                  'test "$(getconf PAGESIZE)" = 4096; cat >/tmp/cache; chmod 700 /tmp/cache; '
                  'dd if=/dev/zero of=/d/f bs=1M count=128 conv=fsync', data=probe.read_bytes())
        rows = bench.cli("exec", bench.holder, "/tmp/cache").splitlines()
        fills = ("written", "small", "sequential")
        if len(rows) != len(fills):
            raise ValueError("Incomplete cache probe output")
        for expected, line in zip(fills, rows):
            row = json.loads(line)
            pairs = row["pairs_ns"]
            if row["fill"] != expected or len(pairs) != 23:
                raise ValueError("Invalid cache probe output")
            if any(len(pair) != 2 or min(pair) <= 0 for pair in pairs):
                raise ValueError("Invalid read or sendfile timing")
            bench.emit(name="cache." + expected, warmups=3, **row)
            ms = [round(statistics.median(column) / 1e6, 3) for column in zip(*pairs[3:])]
            print(expected, "read/sendfile ms", *ms, "pages dropped", row["dropped"], flush=True)


def read_paths(bench, probe):
    info = bench.cli("run", "--rm", "--network", "none", "alpine", "sh", "-ec",
                     "uname -r; getconf PAGESIZE; grep -m1 '^Features' /proc/cpuinfo")
    bench.emit(name="guest", details=info.decode().splitlines())
    bench.cli("volume", "create", bench.prefix)
    try:
        if probe:
            volume_cache(bench, probe)
        else:
            read_path(bench, "volume", bench.prefix)
            read_path(bench, "bind", str(bench.project))
    finally:
        bench.cli("volume", "rm", bench.prefix)


def launches(bench, client=None):
    bench.measure("cli.run", bench.attached)
    bench.measure("cli.parallel", bench.parallel, "containers/s", 4)
    bench.measure("api.lifecycle", bench.lifecycle)
    if client:
        def native():
            subprocess.run([client, "run", "--rm", "--network", "none", "alpine", "true"],
                           env=bench.env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                           check=True, timeout=30)

        bench.measure("native.run", native)
        bench.measure("api.attached", lambda: attached(bench))
        paced(bench)


def workloads(bench):
    launches(bench)
    with bench.service(bench.holder, "--network", "none", "alpine", "sleep", "300"):
        bench.measure("api.exec", bench.execute, check=bench.inspect)
        script = 'i=0; while [ "$i" -lt 500 ]; do (exit 0); i=$((i+1)); done'
        bench.measure("fork", lambda: bench.cli("exec", bench.holder, "sh", "-ec", script))
    # The API 1.52 pacing probe runs only on Wick and affects the first
    # exec batch. Give both engines the same lead-in to exec and fork.
    if bench.mode == "wick":
        paced(bench)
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
    workload = parser.add_mutually_exclusive_group()
    workload.add_argument("--launch", action="store_true",
                          help="measure cached launches, including the native CLI on Wick")
    workload.add_argument("--read-paths", action="store_true",
                          help="isolate 1 GiB guest, exec and run read times")
    workload.add_argument("--bind-refills", action="store_true",
                          help="time 1 GiB bind reads after idle, on repeat and across launches")
    workload.add_argument("--bind-freshness", action="store_true",
                          help="verify host mapped edits, flush, unmap and positional write")
    workload.add_argument("--volume-cache", action="store_true",
                          help="compare 128 MiB cached reads after different fills (requires Zig)")
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--wick", type=Path)
    choice.add_argument("--kiri-hvf", action="store_true")
    args = parser.parse_args()
    name = "kiri" if args.kiri_hvf else "wick"
    log = args.output.with_suffix(".daemon.log")
    with tempfile.TemporaryDirectory(dir=Path.home(), prefix="wb-") as tmp:
        home = Path(tmp)
        probe = None
        if args.volume_cache:
            probe = home / "cache-probe"
            subprocess.run(["zig", "build-exe", Path(__file__).with_name("volume_cache.zig"),
                            "-target", "aarch64-linux", "-OReleaseSafe", "-fstrip",
                            f"-femit-bin={probe}"], check=True, timeout=180)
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
            if args.launch:
                launches(bench, args.wick.resolve() if args.wick else None)
                if bench.cli("ps", "-aq").strip():
                    raise RuntimeError("launch left containers behind")
            elif args.read_paths or args.volume_cache or args.bind_refills or args.bind_freshness:
                if args.wick:
                    kernel = args.wick.resolve().parents[1] / "share/wick/Image"
                    bench.emit(name="kernel", sha256=hashlib.sha256(kernel.read_bytes()).hexdigest())
                if args.bind_freshness:
                    bind_freshness(bench)
                elif args.bind_refills:
                    bind_refills(bench)
                else:
                    read_paths(bench, probe)
            else:
                workloads(bench)
        if args.wick:
            check_guest_log((home / ".wick/wick-engine.log").read_text())
    # Bench.measure records per-row failures so later probes can still run.
    with args.output.open() as samples:
        failed = {row["name"] for row in map(json.loads, samples)
                  if row.get("status", "ok") != "ok"}
    if failed:
        raise RuntimeError(f"Incomplete benchmarks in {args.output}: {sorted(failed)}")


if __name__ == "__main__":
    main()
