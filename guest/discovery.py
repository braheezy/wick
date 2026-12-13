"""Bounded macOS detector for the 104 known inputs of the disposable benchmark."""

import hashlib
import os
import select
import stat

# macOS 27.2 SDK sys/fcntl.h. Python 3.9 lacks these two openat flags.
BENEATH = 0x00001000
NOFOLLOW_ANY = 0x20000000
FLAGS = os.O_RDONLY | os.O_NONBLOCK | BENEATH | NOFOLLOW_ANY
# macOS 27.2 SDK sys/event.h, EVFILT_VNODE and NOTE_*.
NOTES = (select.KQ_NOTE_WRITE | select.KQ_NOTE_EXTEND | select.KQ_NOTE_ATTRIB |
         select.KQ_NOTE_DELETE | select.KQ_NOTE_RENAME | select.KQ_NOTE_REVOKE)
FILES = tuple(f"pkg{group}/" + ("dep" if part == 12 else f"part{part}")
              for group in range(8) for part in range(13))
DIRS = tuple(f"pkg{group}" for group in range(8))
LIMIT = len(FILES) + len(DIRS)


class RootChanged(Exception):
    pass


def identity(info):
    return info.st_dev, info.st_ino


def stamp(info):
    return identity(info), info.st_size, info.st_ctime_ns, info.st_mtime_ns


def content(fd, index):
    size = 1 if index % 13 == 12 else (65536 if index == 102 else 128)
    data = os.pread(fd, size + 1, 0)
    if len(data) != size:
        raise ValueError("unexpected input length")
    return hashlib.blake2s(data).digest()


class Detector:
    """Only the benchmark owner drains and closes watches. No background tasks."""

    def __init__(self, root, mode):
        self.root = root
        self.mode = mode
        self.queue = None
        self.watches = {}
        self.baseline = {}
        self.directories = {}
        self.lost = False
        self.fd = os.open(root, os.O_DIRECTORY | os.O_NOFOLLOW)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.drop()
        os.close(self.fd)

    def check_root(self):
        if identity(self.root.lstat()) != identity(os.fstat(self.fd)):
            raise RootChanged

    def drop(self):
        self.lost = True
        if self.queue is not None:
            self.queue.close()
            self.queue = None
        for fd in self.watches.values():
            os.close(fd)
        self.watches.clear()

    def watch(self, index, fd):
        # Close obsolete descriptors only after registration succeeds.
        change = select.kevent(fd, filter=select.KQ_FILTER_VNODE,
                               flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=NOTES)
        self.queue.control([change], 0, 0)
        old = self.watches.get(index)
        self.watches[index] = fd
        if old is not None:
            os.close(old)

    def drain(self):
        if self.queue is None:
            return set()
        indexes = {fd: index for index, fd in self.watches.items()}
        events = self.queue.control(None, LIMIT + 1, 0)
        if len(events) > LIMIT or any(
                e.ident not in indexes or e.flags & select.KQ_EV_ERROR or
                e.fflags & select.KQ_NOTE_REVOKE for e in events):
            self.drop()
            return set()
        return {indexes[e.ident] for e in events}

    def inspect(self, index, name, reopen, force):
        old = self.baseline.get(index)
        fd = os.open(name, FLAGS, dir_fd=self.fd) if reopen else self.watches[index]
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("non-regular source")
            if force or old is None or stamp(info) != old[0]:
                digest = content(fd, index)
                if stamp(info) != stamp(os.fstat(fd)):
                    raise RuntimeError("unstable input")
            else:
                digest = old[1]
            if reopen and self.queue is not None:
                self.watch(index, fd)
            return stamp(info), digest
        finally:
            if reopen and self.watches.get(index) != fd:
                os.close(fd)

    def reconcile(self):
        # Called at a quiescent build boundary. Notifications are hints.
        # Check every directory identity and retained file stamp even on hits.
        self.check_root()
        events = self.drain()
        full = self.lost
        scan = self.mode == "scan" or full or not events
        if self.mode == "kqueue" and self.queue is None:
            self.queue = select.kqueue()
        directories = {}
        refresh = set()
        for group, name in enumerate(DIRS):
            index = len(FILES) + group
            fd = os.open(name, FLAGS | os.O_DIRECTORY, dir_fd=self.fd)
            try:
                current = stamp(os.fstat(fd))
                directories[group] = current
                old = self.directories.get(group)
                if old and old[0] != current[0]:
                    full = True
                if old != current or index in events:
                    refresh.add(group)
                if self.queue is not None and (index not in self.watches or old != current):
                    self.watch(index, fd)
            finally:
                if self.watches.get(index) != fd:
                    os.close(fd)
        updated = {}
        changed = []
        for i, name in enumerate(FILES):
            reopen = scan or full or i in events or i // 13 in refresh
            updated[i] = self.inspect(i, name, reopen, scan or full or i in events)
            if i in self.baseline and updated[i][1] != self.baseline[i][1]:
                changed.append(i)
        self.check_root()
        self.directories = directories
        self.baseline = updated
        self.lost = False
        return changed, full, len(events)
