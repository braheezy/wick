"""Disposable Git 2.43 git-status(1) porcelain v1 -z and git-ls-files(1)."""
import functools
import hashlib
import os
from pathlib import Path
import re
import resource
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time

TOOLS = ("git", "ld-linux-aarch64.so.1", "libc.so.6", "libpcre2-8.so.0", "libz.so.1")
PATHS = {f"p{i}/a{j:02}" for i in range(8) for j in range(16)}
COMMANDS = dict(walk=["ls-files", "--others", "-z"], tracked=["ls-files", "--cached", "-z"],
                status=["status", "--porcelain=v1", "--untracked-files=all", "-z"])
ENV = dict(PATH=os.environ["PATH"], HOME="/nonexistent", GIT_CONFIG_NOSYSTEM="1", LC_ALL="C",
           GIT_OPTIONAL_LOCKS="0", GIT_AUTHOR_DATE="2025-01-01T00:00:00Z",
           GIT_COMMITTER_DATE="2025-01-01T00:00:00Z")


@functools.lru_cache(maxsize=1)
def executable():
    path = shutil.which("git")
    if path == "/usr/bin/git":
        return subprocess.check_output(["xcrun", "-f", "git"], text=True, timeout=10).strip()
    if not path:
        raise RuntimeError("host git required")
    return str(Path(path).resolve())


def git(repo, *args, **extra):
    return subprocess.check_output([executable(), *args], cwd=repo, env=dict(ENV, **extra), timeout=10)


def prepare(repo):
    repo.mkdir()
    git(repo, "init", "-q", "--template=", "-b", "main")
    for path in sorted(PATHS):
        file = repo / path
        file.parent.mkdir(exist_ok=True)
        file.write_bytes(path.encode().ljust(128, b"."))
    git(repo, "add", ".")
    git(repo, "-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")


def edit(repo):
    git(repo, "mv", "p3/a03", "p3/moved")
    (repo / "p0/a00").write_bytes(b"x" * 128)
    (repo / "p1/new").write_bytes(b"new")
    (repo / "p2/a02").unlink()


def expected(dirty, op):
    tracked = (PATHS - {"p3/a03"}) | {"p3/moved"} if dirty else PATHS
    walk = (tracked - {"p2/a02"}) | {"p1/new"} if dirty else tracked
    if op == "status":
        data = b" M p0/a00\0 D p2/a02\0R  p3/moved\0p3/a03\0?? p1/new\0" if dirty else b""
    else:
        data = b"".join(p.encode() + b"\0" for p in sorted(walk if op == "walk" else tracked))
    return hashlib.sha256(data).hexdigest()


def schedule():
    for dirty in (False, True):
        for i in range(11):
            for op in ("walk", "status"):
                yield dirty, i, op
        yield dirty, 0, "tracked"


def sample():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (round((usage.ru_utime + usage.ru_stime) * 1e9), time.monotonic_ns(), 0, 0, usage.ru_maxrss)


def native(repo):
    for dirty, i, op in schedule():
        if dirty and i == 0 and op == "walk":
            edit(repo)
        start = sample()
        env = {"GIT_INDEX_FILE": str(repo.parent / "absent")} if op == "walk" else {}
        result = git(repo, *COMMANDS[op], **env)
        digest = hashlib.sha256(result).hexdigest()
        yield op, digest, start, sample()


def guest(root, probe, image, tools, local):
    for name in TOOLS:
        shutil.copyfile(tools / name, root / name)
    marker = root / ".step"
    marker.write_bytes(bytes([0, 254 if local else 255]))
    with subprocess.Popen([probe, root, image, "2048", "0"], stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) as vm:
        timer = threading.Timer(60, vm.kill)
        timer.start()
        released = False
        events = iter(["setup", "ready"] + ["begin", "result"] * 23 +
                      ["edit"] + ["begin", "result"] * 23)
        rss = now = None
        try:
            for line in vm.stdout:
                if "mirror_resident=" in line:
                    rss = int(line.split("=")[-1])
                elif "cycle_cpu_ns=" in line:
                    counters = re.findall(r"=(\d+)", line)
                    if rss is None or len(counters) != 4:
                        raise ValueError("missing VM counters")
                    now = (*map(int, counters), rss)
                    rss = None
                elif "cycle repo " in line:
                    event = line.split("cycle repo ")[1].strip()
                    kind = "result" if " " in event else event
                    if now is None or kind != next(events, None):
                        raise ValueError(("unexpected VM event", event))
                    if event in ("setup", "begin"):
                        start = now
                    elif event == "ready":
                        print("guest setup wall_ms cpu_ms requests resident_bytes",
                              (now[1] - start[1]) / 1e6, (now[0] - start[0]) / 1e6,
                              now[2] - start[2], now[4])
                    elif event == "edit":
                        edit(root / "repo")
                        with marker.open("r+b") as f:
                            f.write(b"\x01")
                    else:
                        op, digest = event.split()
                        yield op, digest, start, now
                    now = None
                elif "VM resources released" in line:
                    released = True
                elif not line.startswith("[") or "tree failed" in line or "fatal:" in line:
                    print(line.rstrip())
            if vm.wait() or not released or next(events, None) is not None:
                raise RuntimeError("incomplete VM trial")
        finally:
            timer.cancel()
            if vm.poll() is None:
                vm.kill()


def report(mode, rows):
    samples = {}
    for dirty, i, op in schedule():
        row = next(rows, None)
        if row is None:
            raise ValueError("missing result")
        actual, digest, start, end = row
        if actual != op or digest != expected(dirty, op):
            raise ValueError((mode, dirty, i, op, actual, digest))
        if op == "tracked":
            continue
        key = ("dirty" if dirty else "clean", op)
        delta = [end[j] - start[j] for j in range(4)]
        samples.setdefault(key, []).append((*delta, end[4]))
    if next(rows, None) is not None:
        raise ValueError("extra result")
    for key, values in samples.items():
        cpu, wall, requests, size, rss = zip(*values[1:])
        print(mode, *key, "first_us median_us max_us cpu_us requests read_bytes resident_bytes",
              *[round(n / 1000) for n in (values[0][1], statistics.median(wall), max(wall),
                                         statistics.median(cpu))],
              statistics.median(requests), statistics.median(size), max(rss), flush=True)


def main(probe, image, directory):
    print(executable(), git(Path.cwd(), "--version").decode().strip())
    for mode in ("native", "local", "live"):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            root = Path(tmp)
            start = time.monotonic_ns()
            prepare(root / "repo")
            print(mode, "fixture ms", (time.monotonic_ns() - start) / 1e6)
            rows = native(root / "repo") if mode == "native" else guest(
                root, probe, image, Path(directory), mode == "local")
            try:
                report(mode, rows)
            finally:
                rows.close()


if __name__ == "__main__":
    main(*sys.argv[1:])
