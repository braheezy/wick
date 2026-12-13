"""Bounded macOS vnode observation for the five fixed assembly paths."""

import hashlib
import os
import select
import stat

from discovery import Detector, FLAGS, stamp

# Both spellings of b.s affect the same object, including a content-preserving rename.
INPUTS = (("a.s", 1), ("b.s", 2), ("moved.s", 2), ("c.s", 4), ("value.h", 8))
MAX_ATTEMPTS = 3


class Unstable(Exception):
    pass


class Observer(Detector):
    """Single owner. A failed pass cannot advance the published dependency set."""

    def __init__(self, root):
        super().__init__(root, "kqueue")
        self.lost = True

    def sample(self, index, name, force):
        try:
            fd = os.open(name, FLAGS, dir_fd=self.fd)
        except FileNotFoundError:
            old = self.watches.pop(index, None)
            if old is not None:
                os.close(old)
            return None
        try:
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
            if before != stamp(os.fstat(fd)) or len(data) != info.st_size:
                raise Unstable
            if not 0 < len(data) <= 8192:
                raise ValueError("invalid assembly input size")
            self.hashed += 1
            return before, hashlib.sha256(data).digest()
        finally:
            if self.watches.get(index) != fd:
                os.close(fd)

    def stable(self, candidate):
        for index, (name, _) in enumerate(INPUTS):
            try:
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
        self.hashed = 0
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
                    self.watch(len(INPUTS), parent)
                except BaseException:
                    os.close(parent)
                    self.drop()
                    raise
            try:
                candidate = {}
                for index, (name, _) in enumerate(INPUTS):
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
            for index, (_, bit) in enumerate(INPUTS):
                old = self.baseline.get(index)
                new = candidate[index]
                if (old and old[1]) != (new and new[1]):
                    mask |= bit
            self.baseline = candidate
            self.lost = False
            return mask, full, attempt
        raise RuntimeError("assembly inputs did not stabilize")
