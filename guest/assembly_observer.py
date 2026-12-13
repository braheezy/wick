"""Bounded macOS vnode observation for the five fixed assembly paths."""

import hashlib
import os
import select
import stat
import subprocess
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

    def __init__(self, binary, root, extra=0):
        self.process = subprocess.Popen([binary, root, str(len(INPUTS) + extra), "assembly"],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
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
        return self.process.stdout.readline(193).split()

    def reconcile(self, barrier=None):
        if barrier:
            if self.request(b"r") != [b"race"]:
                raise RuntimeError("missing observation barrier")
            barrier()
            reply = self.request(b"a")
        else:
            reply = self.request(b"l" if self.lost else b"s")
        if len(reply) != 9:
            raise RuntimeError("invalid observer result")
        (mask, full, retries, self.watch_count, self.opens, self.metadata,
         self.bytes_hashed, self.hashed, self.cpu_ns) = map(int, reply)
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
