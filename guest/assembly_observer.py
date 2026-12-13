"""Bounded macOS vnode observation for the five fixed assembly paths."""

import hashlib
import os
import select
import stat
import subprocess
import sys
import time

from discovery import Detector, FLAGS, stamp

# Both spellings of b.s affect the same object, including a content-preserving rename.
INPUTS = (("a.s", 1), ("b.s", 2), ("moved.s", 2), ("c.s", 4), ("value.h", 8))
MAX_ATTEMPTS = 3


class Unstable(Exception):
    pass


class Observer(Detector):
    """Single owner. A failed pass cannot advance the published dependency set."""

    def __init__(self, root, extra=0):
        self.inputs = INPUTS + tuple((f"extra{i}.s", 4) for i in range(extra))
        super().__init__(root, "kqueue")
        self.lost = True

    @property
    def watch_count(self):
        return len(self.watches)

    def check_root(self):
        self.metadata += 2
        super().check_root()

    def sample(self, index, name, force):
        self.opens += 1
        try:
            fd = os.open(name, FLAGS, dir_fd=self.fd)
        except FileNotFoundError:
            old = self.watches.pop(index, None)
            if old is not None:
                os.close(old)
            return None
        try:
            self.metadata += 1
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("non-regular assembly input")
            before = stamp(info)
            prior = self.baseline.get(index)
            # Watch before reading a new inode, including after atomic replace.
            if index not in self.watches or prior is None or before[0] != prior[0][0]:
                self.watch(index, fd)
                force = True
            if not force and prior[0] == before:
                return prior
            data = os.pread(fd, 8193, 0)
            self.metadata += 1
            if before != stamp(os.fstat(fd)) or len(data) != info.st_size:
                raise Unstable
            if not 0 < len(data) <= 8192:
                raise ValueError("invalid assembly input size")
            self.hashed += 1
            self.bytes_hashed += len(data)
            return before, hashlib.sha256(data).digest()
        finally:
            if self.watches.get(index) != fd:
                os.close(fd)

    def stable(self, candidate):
        for index, (name, _) in enumerate(self.inputs):
            try:
                self.metadata += 1
                current = stamp(os.stat(name, dir_fd=self.fd, follow_symlinks=False))
            except FileNotFoundError:
                current = None
            entry = candidate[index]
            if current != (entry[0] if entry else None):
                return False
        self.check_root()
        events = self.drain()
        return self.queue is not None and not events

    def reconcile(self, barrier=None):
        self.hashed = self.opens = self.metadata = self.bytes_hashed = self.cpu_ns = 0
        for attempt in range(MAX_ATTEMPTS):
            self.check_root()
            events = self.drain()
            full = self.lost
            if self.queue is None:
                self.queue = select.kqueue()
                # Missing inputs have no vnode. Watch the parent through
                # the final drain so creation during validation forces retry.
                parent = os.dup(self.fd)
                try:
                    self.watch(len(self.inputs), parent)
                except BaseException:
                    os.close(parent)
                    self.drop()
                    raise
            try:
                candidate = {}
                for index, (name, _) in enumerate(self.inputs):
                    candidate[index] = self.sample(index, name, full or index in events)
                    if index == 2 and barrier is not None:
                        barrier()
                        barrier = None
                if not self.stable(candidate):
                    raise Unstable
            except Unstable:
                self.drop()
                continue
            mask = 0
            for index, (_, bit) in enumerate(self.inputs):
                old = self.baseline.get(index)
                new = candidate[index]
                if (old and old[1]) != (new and new[1]):
                    mask |= bit
            self.baseline = candidate
            self.lost = False
            return mask, full, attempt
        raise RuntimeError("assembly inputs did not stabilize")


class Retained:
    """One synchronous Zig helper per root. No worker holds a guest pointer."""

    def __init__(self, binary, root, extra=0, directory=False, pressure_test=False, bulk=False):
        mode = "assembly-directory" if directory else "assembly"
        self.bulk = bulk
        if bulk:
            mode = "assembly-bulk"
        self.directory = directory or bulk
        command = [binary, root, str(len(INPUTS) + extra), mode]
        if pressure_test:
            command = [sys.executable, "-B", __file__, *command]
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.lost = False

    def __enter__(self):
        return self

    def __exit__(self, kind, *_):
        if kind:
            self.process.kill()
        try:
            self.process.communicate(None if kind else b"q", timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
            raise
        if not kind and self.process.returncode:
            raise RuntimeError("observer shutdown failed")

    def drop(self):
        self.lost = True

    def request(self, command):
        self.process.stdin.write(command)
        self.process.stdin.flush()
        if not select.select([self.process.stdout], [], [], 5)[0]:
            raise RuntimeError("observer timeout")
        return self.process.stdout.readline(257).split()

    def reconcile(self, barrier=None):
        if barrier:
            if self.request(b"r") != [b"race"]:
                raise RuntimeError("missing observation barrier")
            barrier()
            reply = self.request(b"a")
        else:
            reply = self.request(b"l" if self.lost else b"s")
        if len(reply) != 12:
            raise RuntimeError("invalid observer result")
        (mask, full, retries, self.watch_count, self.opens, self.metadata,
         self.bytes_hashed, self.hashed, self.cpu_ns, self.peak_fds, self.metadata_bytes, self.changed) = map(int, reply)
        if self.directory and (self.watch_count != 1 or self.peak_fds > 3):
            raise RuntimeError("directory descriptor bound exceeded")
        if not (0 <= mask <= 15 and full in (0, 1) and 0 <= retries < MAX_ATTEMPTS):
            raise RuntimeError("invalid observation boundary")
        self.lost = False
        return mask, bool(full), retries


def pressure(binary, root, edit):
    """Host-only descriptor sweep. Extra sources are observed, never assembled."""
    results = []
    for extra in (0, 96):
        for i in range(extra):
            (root / f"extra{i}.s").write_bytes(b"// stable\n" * 32)
        for observer in (Observer(root, extra), Retained(binary, root, extra)):
            with observer:
                edit(root, 0)
                observer.reconcile()
                peak = observer.watch_count
                totals = dict(opens=0, metadata=0, bytes_hashed=0, cpu_ns=0, wall_ns=0)
                for step in range(1, 21):
                    expected = edit(root, step)
                    start = time.monotonic_ns()
                    cpu = time.thread_time_ns()
                    if step in (12, 18):
                        observer.drop()
                    mask, full, retries = observer.reconcile()
                    totals["cpu_ns"] += time.thread_time_ns() - cpu + observer.cpu_ns
                    totals["wall_ns"] += time.monotonic_ns() - start
                    if mask != expected or full != (step in (12, 18)) or retries:
                        raise RuntimeError("unexpected pressure sweep change")
                    peak = max(peak, observer.watch_count)
                    for key in ("opens", "metadata", "bytes_hashed"):
                        totals[key] += getattr(observer, key)
                results.append(dict(observer=type(observer).__name__, files=4 + extra,
                                    peak_watches=peak, **totals))
        first, second = results[-2:]
        if (first["bytes_hashed"] != second["bytes_hashed"] or
                first["peak_watches"] != second["peak_watches"] or
                second["opens"] >= first["opens"]):
            raise RuntimeError("retained descriptor regression")
    return results


def distant_edit(root, extra, step):
    # Four batches of edits spread across the last three quarters of the tree.
    index = extra - 1 - ((step - 1) // 5) * (extra // 4)
    path = root / f"extra{index}.s"
    data = f"// {step:03d}\n".encode() * 32
    case = (step - 1) % 5
    if case == 0:
        return 0
    if case == 1:
        before = path.stat()
        path.write_bytes(data)
        os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
    elif case == 2:
        tmp = path.with_suffix(".saving")
        tmp.write_bytes(data)
        tmp.replace(path)
    elif case == 3:
        path.unlink()
    else:
        path.write_bytes(data)
    return 4


def sweep(observer, root, extra, edit, shifted, noise):
    totals = dict(opens=0, metadata=0, metadata_bytes=0, bytes_hashed=0, cpu_ns=0, wall_ns=0)
    for step in range(1, 21):
        expected = distant_edit(root, extra, step) if shifted else edit(root, step)
        start = time.monotonic_ns()
        cpu = time.thread_time_ns()
        if step in (12, 18):
            observer.drop()
        mask, full, retries = observer.reconcile()
        totals["cpu_ns"] += time.thread_time_ns() - cpu + observer.cpu_ns
        totals["wall_ns"] += time.monotonic_ns() - start
        if mask != expected or full != (step in (12, 18)) or retries:
            raise RuntimeError(f"incorrect source set at edit {step}")
        for key in ("opens", "metadata", "metadata_bytes", "bytes_hashed"):
            totals[key] += getattr(observer, key)
    return dict(files=4 + extra, shifted=shifted, directory=observer.directory, bulk=observer.bulk, noise=noise,
                peak_fds=observer.peak_fds, **totals)


def directory_pressure(binary, edit, reverse=False, bulk=False):
    from pathlib import Path
    from tempfile import TemporaryDirectory

    results = []
    cases = [(0, 0), (96, 0), (252, 0), (1020, 0)]
    if bulk:
        cases += [(12, 0), (28, 0), (60, 0), (96, 512)]
    for extra, noise in cases:
        for candidate in (reverse, not reverse):
            with TemporaryDirectory() as folder:
                root = Path(folder).resolve()
                edit(root, 0)
                if bulk:
                    for i in range(noise):
                        (root / f"untracked{i}").touch()
                    (root / "other").mkdir()
                    (root / "extra01.s").write_text("unrelated")
                    (root / "unrelated").symlink_to("missing")
                for i in range(extra):
                    (root / f"extra{i}.s").write_bytes(b"// 000\n" * 32)
                with Retained(binary, root, extra, directory=bulk or candidate,
                              pressure_test=True, bulk=bulk and candidate) as observer:
                    if observer.reconcile() != (15, True, 0):
                        raise RuntimeError("missing initial source scan")
                    results.append(sweep(observer, root, extra, edit, False, noise))
                    if extra:
                        results.append(sweep(observer, root, extra, edit, True, noise))
                    edit(root, 2)
                    if observer.reconcile(lambda: edit(root, 3)) != (3, True, 1):
                        raise RuntimeError("unstable generation published")
    kind = "bulk" if bulk else "directory"
    for result in results:
        if result[kind]:
            control = next(r for r in results if not r[kind] and
                           r["noise"] == result["noise"] and r["files"] == result["files"] and
                           r["shifted"] == result["shifted"])
            if result["bytes_hashed"] != control["bytes_hashed"]:
                raise RuntimeError("unequal hashing across descriptor policies")
    return results

if __name__ == "__main__":
    # Set limits only in disposable sweep children, before starting the timer.
    import resource
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    target = 32 if sys.argv[4] in ("assembly-directory", "assembly-bulk") else max(soft, int(sys.argv[3]) + 32)
    resource.setrlimit(resource.RLIMIT_NOFILE, (target, hard))
    os.execv(sys.argv[1], sys.argv[1:])
