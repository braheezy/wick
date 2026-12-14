"""Compare a live macOS worktree and guest tmpfs in one Alpine container."""
import hashlib
import os
from pathlib import Path
import shutil
import statistics
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "guest"))
import repository_bench as repo

LOADER = "/tmp/tools/ld-linux-aarch64.so.1 --library-path /tmp/tools"
GIT = f"GIT_OPTIONAL_LOCKS=0 {LOADER} /tmp/tools/git"
CC = f"{LOADER} /tmp/tools/tcc -nostdlib"
ROUNDS = 20
MODULES = 8


def sample(shell, command):
    start = time.monotonic_ns()
    result = shell(command)
    return result, (time.monotonic_ns() - start) / 1e6


def report(label, samples):
    for root, times in samples.items():
        if len(times) != ROUNDS:
            raise RuntimeError(("incomplete sample", label, root))
        print(label, root, "exec ms median", round(statistics.median(times), 2),
              "p95", round(sorted(times)[18], 2), "samples", [round(t, 2) for t in times],
              flush=True)


def git_status(shell, path, mirror=None):
    command = " ".join(repo.COMMANDS["status"])
    for dirty in (False, True):
        if dirty:
            before = (path / "p0/a00").stat()
            repo.edit(path)
            os.utime(path / "p0/a00", ns=(before.st_atime_ns, before.st_mtime_ns))
        reference = repo.git(path, *repo.COMMANDS["status"])
        if hashlib.sha256(reference).hexdigest() != repo.expected(dirty, "status"):
            raise RuntimeError(("unexpected host git status", reference))
        local = "/tmp/dirty" if dirty else "/tmp/clean"
        shell(f"cp -R repo {local}")
        private = f"cd repo; GIT_INDEX_FILE=/tmp/index {GIT} {command}"
        # A staged rename changes the host index. Seed each state separately.
        setup = ("cd repo; cp .git/index /tmp/index; chmod u+w /tmp/index; "
                 f"GIT_INDEX_FILE=/tmp/index {LOADER} /tmp/tools/git {command}")
        output, elapsed = sample(shell, setup)
        if output != reference:
            raise RuntimeError(("private index setup", output, reference))
        print("index refresh ms", round(elapsed, 2), flush=True)
        commands = {"repo": f"cd repo; {GIT} {command}", "private": private,
                    local: f"cd {local}; {GIT} {command}"}
        if mirror:
            print("Git barrier ms, bytes", mirror.sync(), flush=True)
            commands["replica"] = f"cd /tmp/replica/repo; {GIT} {command}"
        times = {key: [] for key in commands}
        for turn in range(ROUNDS + 1):
            for root in reversed(times) if turn % 2 else times:
                if root == "replica":
                    start = time.monotonic_ns()
                    mirror.sync()
                    output = shell(commands[root])
                    elapsed = (time.monotonic_ns() - start) / 1e6
                else:
                    output, elapsed = sample(shell, commands[root])
                if output != reference:
                    raise RuntimeError(("unexpected guest git status", root, output, reference))
                if turn:
                    times[root].append(elapsed)
        report("git dirty" if dirty else "git clean", times)
        if not dirty:
            check_index_edits(shell, path, private)


def check_index_edits(shell, path, private):
    leaf = path / "p0/a00"
    original = leaf.read_bytes()
    stamp = leaf.stat()
    for atomic in (False, True):
        target = path / "swap" if atomic else leaf
        target.write_bytes(b"!" * len(original))
        os.utime(target, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        if atomic:
            target.replace(leaf)
        if shell(private) != b" M p0/a00\0":
            raise RuntimeError(("private index missed edit", atomic))
        leaf.write_bytes(original)
        if shell(private):
            raise RuntimeError(("private index missed restoration", atomic))


# Compare contents so even same-size edits with restored mtimes are inputs.
# The fixture contains independent translation units without headers.
BUILD = f"""
    cd "$1"
    out=$2
    n=0
    for file in *.c; do
        if test -f "$out/$file" && cmp -s "$file" "$out/$file"; then
            continue
        fi
        {CC} -c "$file" -o "$out/$file.o"
        cp "$file" "$out/$file"
        n=$((n+1))
    done
    cd "$out"
    {CC} -L/tmp/tools -o app *.o /tmp/tools/libc.so.6
    code=0
    {LOADER} ./app || code=$?
    echo "$n $code"
    sha256sum *.o app
"""


def build(shell, work, mirror=None):
    source = work / "src"
    source.mkdir(exist_ok=mirror is not None)
    decl = "".join(f"int f{i}(void);" for i in range(MODULES))
    expr = "+".join(f"f{i}()" for i in range(MODULES))
    (source / "entry.c").write_text(decl + f"void _exit(int); void _start(void){{_exit({expr});}}\n")
    for i in range(MODULES):
        (source / f"m{i}.c").write_text(f"int f{i}(void){{return {i};}}\n")
    shell("mkdir /tmp/live /tmp/local; cp -R src /tmp/src; cp -R src /tmp/ref; chmod u+w /tmp/src/m0.c /tmp/ref/m0.c")
    targets = {"src": "/tmp/live", "/tmp/src": "/tmp/local"}
    if mirror:
        shell("mkdir /tmp/mirror-out")
        targets["/tmp/replica/src"] = "/tmp/mirror-out"
    times = {key: [] for key in targets}
    leaf = source / "m0.c"
    for turn in range(ROUNDS + 1):
        value = 10 + turn
        data = f"int f0(void){{return {value};}}"
        shell(f"echo '{data}' >/tmp/src/m0.c; echo '{data}' >/tmp/ref/m0.c; mkdir /tmp/ref{turn}")
        clean = shell(BUILD, "/tmp/ref", f"/tmp/ref{turn}")
        count, hashes = clean.split(b"\n", 1)
        code = value + sum(range(MODULES))
        if count != f"{MODULES + 1} {code}".encode():
            raise RuntimeError(("clean build failed", turn, clean))
        changed = 1 if turn else MODULES + 1
        edited = False
        for root in reversed(targets) if turn % 2 else targets:
            # Edit immediately before the first host-dependent build so a
            # reference or guest-local exec cannot absorb a native barrier.
            if not edited and root != "/tmp/src":
                edited = True
                if turn % 2:
                    stamp = leaf.stat()
                    leaf.write_text(data + "\n")
                    os.utime(leaf, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                else:
                    swap = source / "swap"
                    swap.write_text(data + "\n")
                    swap.replace(leaf)
            start = time.monotonic_ns()
            if root == "/tmp/replica/src":
                output = mirror.build(shell, BUILD, root, targets[root])
            else:
                output = shell(BUILD, root, targets[root])
            elapsed = (time.monotonic_ns() - start) / 1e6
            if output != f"{changed} {code}\n".encode() + hashes:
                raise RuntimeError(("incremental mismatch", root, turn, output, clean))
            if turn:
                times[root].append(elapsed)
    report("incremental C", times)


def run(cli, execute, work, tools, mirror=None):
    (work / "tools").mkdir()
    for name in (*repo.TOOLS, "tcc", "libm.so.6", "libdl.so.2", "libpthread.so.0"):
        shutil.copyfile(tools / name, work / "tools" / name)
    repo.prepare(work / "repo")
    cli("run", "-d", "--name", "dev", "-v", f"{work}:/workspace:ro",
        "-w", "/workspace", "alpine", "sleep", "180")

    def shell(script, *args):
        return execute("sh", "-ec", script, "probe", *args)

    versions = shell("test -c /dev/null && test -c /dev/zero && test -c /dev/random && "
                     "test -c /dev/urandom || exit 1; test ! -e /dev/vda; "
                     "cp -R tools /tmp/; chmod +x /tmp/tools/*; " + GIT + " --version; " + LOADER + " /tmp/tools/tcc -v")
    before = int(time.time())
    guest = int(shell("date +%s"))
    if not before - 2 <= guest <= int(time.time()) + 2:
        raise RuntimeError(("guest realtime outside host window", before, guest))
    print(versions.decode(), flush=True)
    if mirror:
        mirror.setup(shell)
    git_status(shell, work / "repo", mirror)
    build(shell, work, mirror)
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
