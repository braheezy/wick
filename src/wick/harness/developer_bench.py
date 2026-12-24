"""Explicit, disposable developer workloads outside the kiri-bench matrix."""
from contextlib import contextmanager
from hashlib import sha256
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

from parity_bench import Bench, now

# Alpine v3.24 main/aarch64. Keep signature verification enabled inside Alpine.
PACKAGES = {
    "musl-1.2.6-r3.apk": "2e17864102278d9049c3a56f1bceed9e8cf287065617e579325123443daed8a5",
    "libncursesw-6.6_p20260516-r0.apk": "51a7aa4b3ec40b144d0801c0544e0a9f62e2a41d04b6067bb5e95786040741c6",
    "lua5.4-5.4.8-r0.apk": "d7111b38a7b67c32c57cc47018b2628b1957df311a35c4c9e0bdbc7510051143",
    "lua5.4-libs-5.4.8-r0.apk": "8c8c3a0bcf83a14068f6c6fe5cd6f05304ba194b561fd93353cf3ba7255024fa",
    "ncurses-terminfo-base-6.6_p20260516-r0.apk": "e0c546b9461bdce206a90bc720cb69aa4628b5a5b8d908c3e5084e00f28f6a9d",
    "readline-8.3.3-r1.apk": "9f0ae0923c02b0d6aba62e9173542b65396ba3f0efefcbf087ea32f1120e7b34",
}
POLICIES = {"pair": "project-ro", "live": "project-ro", "sync": "workspace-ro", "snapshot": "project-snapshot"}
COUNT = 1000
INSTALL = "sh /d/install"
BUILD = "sh /d/build"
USER = ("--user", "65534:65534")
INSTALL_SCRIPT = """set -e
mkdir /tmp/env
apk --repositories-file /dev/null --keys-dir /etc/apk/keys --root /tmp/env --initdb --usermode --no-network --no-scripts add /d/*.apk >/tmp/log 2>&1 || {
    tail -c22 /tmp/log >&2
    exit 41
}
test -x /tmp/env/usr/bin/luac5.4
"""
BUILD_SCRIPT = """set -e
export LD_LIBRARY_PATH=/tmp/env/usr/lib
/tmp/env/usr/bin/luac5.4 -o /tmp/app /d/src/*.lua
/tmp/env/usr/bin/lua5.4 /tmp/app
"""


def fixture(root, packages):
    project = root / "project"
    (project / "src").mkdir(parents=True)
    (project / "install").write_text(INSTALL_SCRIPT)
    (project / "build").write_text(BUILD_SCRIPT)
    for name, digest in PACKAGES.items():
        data = (Path(packages) / name).read_bytes()
        if sha256(data).hexdigest() != digest:
            raise ValueError(name)
        (project / name).write_bytes(data)
    for i in range(COUNT):
        (project / "src" / f"{i:04}.lua").write_text("x=(x or 0)+1\n")
    (project / "src/last.lua").write_text("print(x)\n")
    return project


def usage(pids):
    raw = subprocess.check_output(["ps", "-p", pids, "-o", "time=,rss="], text=True)
    cpu = rss = 0
    if len(raw.splitlines()) != len(pids.split(",")):
        raise RuntimeError("missing VM process")
    for line in raw.splitlines():
        stamp, size = line.split()
        minutes, seconds = stamp.split(":")
        cpu += 60 * int(minutes) + float(seconds)
        rss += int(size)
    return cpu, rss


@contextmanager
def resources(bench, pids):
    before, idle = usage(pids)
    start = now()
    time.sleep(5)
    after, rss = usage(pids)
    pct = (after - before) * 1e11 / (now() - start)
    peak = [max(idle, rss)]
    stop = threading.Event()
    errors = []

    def sample():
        try:
            while not stop.wait(.1):
                peak[0] = max(peak[0], usage(pids)[1])
        except Exception as err:
            errors.append(err)

    worker = threading.Thread(target=sample)
    worker.start()
    try:
        yield
    finally:
        stop.set()
        worker.join()
    if errors:
        raise errors[0]
    bench.emit(name="usage", status="ok", idle_cpu_pct=pct, idle_kib=rss, peak_kib=peak[0])
    print("idle CPU %, idle / peak RSS MiB", pct, rss/1024, peak[0]/1024, flush=True)


def once(bench, name, action, extra=0):
    start = now()
    action()
    ns = now() - start + extra
    bench.emit(name=name, status="ok", value=ns/1e6, ns=ns, unit="ms", setup_ns=extra)
    print(name, ns/1e6, flush=True)


def concurrent(bench):
    def execute():
        bench.cli("exec", bench.holder, "true")
    with bench.service(bench.prefix+"other", "--network", "none", "alpine", "sleep", "3600"):
        bench.measure("exec.sibling", execute)
    bench.measure("exec.alone", execute)


def exercise(bench, policy, pids, setup):
    cli = bench.cli
    mount = (*USER, "-v", f"{bench.project}:/d:ro")
    run = ("run", "--rm", "--network", "none")
    tag = "alpine:3.21"
    if policy == "live" and (not bench.external or not cli("images", "-q", tag).strip()):
        once(bench, "pull.new_tag", lambda: cli("pull", "-q", tag, timeout=300))
        try:
            once(bench, "launch.new_tag", lambda: cli(*run, tag, "true"))
        finally:
            if bench.external:
                cli("rmi", tag)
    once(bench, "pull.initial", lambda: cli("pull", "-q", "alpine", timeout=300))
    if policy == "pair":
        with bench.service(bench.holder, "--network", "none", *mount, "alpine", "sleep", "3600"):
            concurrent(bench)
        return
    once(bench, "launch.initial", lambda: cli(*run, "alpine", "true"))
    with resources(bench, pids):
        def install():
            cli(*run, *mount, "alpine", "sh", "-ec", INSTALL)

        def verify(data, total):
            if data != f"{total}\n".encode():
                raise RuntimeError(("unexpected build output", data[:80], total))

        def fresh():
            result = cli(*run, *mount, "alpine", "sh", "-ec", INSTALL + "; " + BUILD)
            verify(result, COUNT)

        once(bench, "install.build.first", fresh, setup)
        bench.measure("install", install)
        bench.measure("install.build", fresh)
        with bench.service(bench.holder, "--network", "none", *mount, "alpine", "sleep", "3600"):
            def execute(command):
                return cli("exec", bench.holder, "sh", "-ec", command)
            execute(INSTALL)
            bench.measure("build.clean", lambda: verify(execute(BUILD), COUNT))
            if policy != "snapshot":
                value = 1
                def edit():
                    nonlocal value
                    value += 1
                    leaf = bench.project / "src/0000.lua"
                    temp = leaf.with_suffix(".tmp")
                    temp.write_text(f"x=(x or 0)+{value}\n")
                    temp.replace(leaf)
                    verify(execute(BUILD), COUNT + value - 1)
                bench.measure("build.edit", edit)
            if bench.external:
                concurrent(bench)
        def cycle():
            name = bench.prefix + "stop"
            cli("run", "-d", "--network", "none", "--name", name, "alpine", "sleep", "3600")
            try:
                start = now()
                cli("stop", "-t", "0", name)
                return {"stop": now() - start}
            finally:
                cli("rm", "-f", name)
        bench.measure("run.stop.remove", cycle)


def wick(probe, staging, kernel, policy, packages, output, seed):
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name, \
            tempfile.TemporaryDirectory(dir=staging) as stage, \
            tempfile.TemporaryFile() as log, open(output, "x") as stream:
        root = Path(name)
        project = fixture(root, packages)
        (root / "store").mkdir(mode=0o700)
        shutil.copyfile(seed, root / "disk")
        mode = "pair" if policy == "pair" else "serve"
        args = [probe, stage, kernel, mode, f"volumes={root}/disk"]
        if policy == "sync":
            args.append("workspace-bulk")
        args.extend([f"{POLICIES[policy]}={project}", f"store={root}/store"])
        with subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT) as vm:
            try:
                for _ in range(400):
                    text = os.pread(log.fileno(), 65536, 0).decode(errors="replace")
                    if "DOCKER_HOST=unix://" in text:
                        sock = text.split("DOCKER_HOST=unix://")[1].splitlines()[0]
                        break
                    if vm.poll() is not None:
                        raise RuntimeError("VM exited")
                    time.sleep(.05)
                else:
                    raise TimeoutError("no socket")
                setup = 0
                if policy == "snapshot":
                    setup = int(re.search(r"snapshot entries=\d+ bytes=\d+ ns=(\d+)", text)[1])
                exercise(Bench(policy, sock, root, stream), policy, str(vm.pid), setup)
                vm.terminate()
                if vm.wait(timeout=20):
                    raise RuntimeError("VM shutdown failed")
            finally:
                if vm.poll() is None:
                    vm.kill()
                vm.wait()
                log.seek(0, 2)
                print(os.pread(log.fileno(), 1600, max(0, log.tell()-1600)).decode(errors="replace"))


if __name__ == "__main__":
    _, socket_path, processes, directory, result = sys.argv
    if not Path(socket_path).is_socket():
        raise ValueError("explicit Kiri socket required")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name, open(result, "x") as stream:
        fixture(Path(name), directory)
        exercise(Bench("kiri", socket_path, Path(name), stream), "live", processes, 0)
