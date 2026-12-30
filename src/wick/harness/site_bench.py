"""Run the Pages workload matrix against managed Wick, Kiri and Colima locally."""
import argparse
from contextlib import contextmanager
from datetime import date
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile
import time

from guest_log import check_guest_log
from parity_bench import Bench, MATRIX, summary

ROOT = Path(__file__).resolve().parents[3]
WICK = ROOT / "zig-out/bench-runtime/bin/wick"
KIRI_DISK_GIB = 16
ENGINES = ("colima", "wick", "kiri")
NAMES = sum(MATRIX.values(), ())


def read(*args):
    return subprocess.check_output(args, text=True, timeout=30).strip()


def check_hvf(log):
    contents = log.read_text()
    if "[kiri-vmm/hvf]" not in contents:
        raise RuntimeError("Cannot confirm HVF from the Kiri daemon log")
    return contents


@contextmanager
def kiri_hvf(home, log):
    # Kiri v0.3.4 crates/kiri-vmm/src/apple.rs Vm::start and hvf/mod.rs
    # enabled_by_env. The daemon reads the switch, not the Docker client.
    path = home / ".kiri/run/docker.sock"
    path.parent.mkdir(parents=True)
    # Kiri 0.3.4 docs/development.md, VM disk and swap. KIRI_DISK_GB
    # only grows the 64 GiB template. Supply a fresh sparse ext4 filesystem.
    disk = home / "data/vm/data.img"
    disk.parent.mkdir(parents=True)
    with disk.open("xb") as image:
        image.truncate(KIRI_DISK_GIB << 30)
    subprocess.run(["mke2fs", "-q", "-t", "ext4", str(disk)], check=True, timeout=60)
    env = dict(PATH=os.environ["PATH"], HOME=str(home), KIRI_DATA_DIR=str(home / "data"),
               KIRI_SOCKET=str(path), KIRI_VMM="hvf", KIRI_MEMORY_MIB="8192", KIRI_CPUS="2",
               KIRI_DISK_GB=str(KIRI_DISK_GIB))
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
                if disk.stat().st_size != KIRI_DISK_GIB << 30:
                    raise RuntimeError("Unexpected Kiri benchmark disk capacity")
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


@contextmanager
def engine(name, home, wick=WICK):
    env = os.environ.copy()
    if name == "wick":
        env["HOME"] = str(home)
        start = [wick, "engine", "start"]
        stop = [wick, "engine", "stop"]
        path = home / ".wick/docker.sock"
    elif name == "colima":
        profile = "wb" + secrets.token_hex(3)
        base = Path.home() / ".colima"
        if os.getenv("COLIMA_HOME") or os.getenv("COLIMA_PROFILE"):
            raise RuntimeError("Unset COLIMA_HOME and COLIMA_PROFILE for a disposable profile")
        path = base / profile / "docker.sock"
        if path.parent.exists() or (base / "_lima" / ("colima-" + profile)).exists():
            raise FileExistsError(profile)
        start = ["colima", "start", profile, "--activate=false", "--cpu", "2", "--memory", "8", "--disk", "16"]
        stop = ["colima", "delete", profile, "--data", "--force"]
    else:
        raise ValueError(name)
    subprocess.run(start, env=env, check=True, timeout=600)
    try:
        for _ in range(120):
            if path.is_socket():
                try:
                    info = Bench(name, str(path), home, None).api("GET", "/info")
                    break
                except (OSError, RuntimeError):
                    pass
            time.sleep(.5)
        else:
            raise TimeoutError(f"{name} did not become ready")
        yield str(path), info
    finally:
        subprocess.run(stop, env=env, check=True, timeout=120)


def measure(name, output):
    # Colima shares the macOS home directory. /private/tmp can be guest-local.
    with tempfile.TemporaryDirectory(dir=Path.home(), prefix="wick-bench-") as temp:
        home = Path(temp)
        (home / "project").mkdir()
        (home / "project").chmod(0o777)
        plugins = home / "config/cli-plugins"
        plugins.mkdir(parents=True)
        (plugins / "docker-buildx").symlink_to(shutil.which("docker-buildx"))
        log = output / "kiri.daemon.log"
        vm = kiri_hvf(home, log) if name == "kiri" else engine(name, home)
        with vm as (path, info), (output / f"{name}.jsonl").open("x") as stream:
            bench = Bench(name, path, home, stream)
            if name == "kiri":
                info = bench.api("GET", "/info")
            print(name, info["NCPU"], info["MemTotal"], flush=True)
            if info["NCPU"] != 2 or not 7 * 2**30 <= info["MemTotal"] <= 8 * 2**30:
                raise ValueError("Expected 2 CPUs and 8 GiB configured memory")
            if bench.cli("ps", "-q").strip():
                raise RuntimeError("Benchmark engine is busy")
            bench.run()
        if name == "wick":
            check_guest_log((home / ".wick/wick-engine.log").read_text())
        if name == "kiri":
            check_hvf(log)


def record(output):
    """Reject partial matrices, filter machine-specific logs and retain timed values."""
    meta = json.loads((output / "run.json").read_text())
    # --collect can run separately from the processes that measured the rows.
    daemon = check_hvf(output / "kiri.daemon.log")
    meta["kiri_backend"] = "HVF"
    meta["kiri_vsock_fallback"] = "published ports go over vsock" in daemon
    rows = {key: {} for key in NAMES}
    for name in ENGINES:
        path = output / f"{name}.jsonl"
        checked = summary(path, name, NAMES)
        samples = {key: [] for key in NAMES}
        for line in path.read_text().splitlines():
            sample = json.loads(line)
            if sample["status"] == "ok":
                samples[sample["name"]].append(sample["value"])
        for key, (unit, median, _) in checked.items():
            if median is None:
                if key in ("cli.run", "cli.exec", "api.lifecycle", "api.exec"):
                    raise ValueError(f"{name} failed {key}")
                rows[key][name] = unit
            else:
                if rows[key].setdefault("unit", unit) != unit:
                    raise ValueError(f"unit mismatch for {key}")
                rows[key][name] = samples[key]
    if any("unit" not in row for row in rows.values()):
        raise ValueError("workload failed on all engines")
    meta["workloads"] = rows
    dest = ROOT / "agents/benchmarks.json"
    dest.write_text(json.dumps(meta, indent=2, allow_nan=False) + "\n")


def metadata():
    return dict(date=date.today().isoformat(), host=read("sysctl", "-n", "machdep.cpu.brand_string"),
                wick=read("git", "rev-parse", "--short", "HEAD"),
                docker=read("docker", "--version").split()[2].rstrip(","),
                kiri=read("kiri", "--version").split()[-1], kiri_disk_gib=KIRI_DISK_GIB,
                colima=read("colima", "version").splitlines()[0].split()[-1],
                iperf=read("iperf3", "--version").splitlines()[0].split()[1])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--engine", choices=ENGINES)
    parser.add_argument("--collect", action="store_true", help="Validate and collect a finished run")
    args = parser.parse_args()
    args.output.mkdir(exist_ok=True, parents=True)
    if args.collect:
        return record(args.output)
    for tool in ("docker", "docker-buildx", "iperf3", "kiri", "colima"):
        if not shutil.which(tool):
            raise SystemExit(f"Missing {tool}")
    if args.engine in (None, "kiri") and not shutil.which("mke2fs"):
        raise SystemExit("Missing mke2fs from e2fsprogs")
    if not args.engine:
        with (args.output / "run.json").open("x") as f:
            json.dump(metadata(), f)
    for name in ([args.engine] if args.engine else ENGINES):
        measure(name, args.output)
    if not args.engine:
        record(args.output)


if __name__ == "__main__":
    main()
