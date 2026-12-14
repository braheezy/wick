"""Disposable macOS workspace experiment. Never point this at a user tree."""
from contextlib import ExitStack
import hashlib
import os
import select
import shutil
import stat
import statistics
import struct
import time

from architecture_bench import request
import project_dev as dev

# macOS 27.2 SDK sys/event.h EVFILT_VNODE. One watch per fixture entry.
REPLACE = select.KQ_NOTE_DELETE | select.KQ_NOTE_RENAME | select.KQ_NOTE_REVOKE
FLAGS = REPLACE | select.KQ_NOTE_WRITE | select.KQ_NOTE_ATTRIB | select.KQ_NOTE_LINK
LIMIT = 512


def sha(data):
    return hashlib.sha256(data).digest()


def read_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError(path)
        data = stream.read(16385)
        if len(data) > 16384:
            raise ValueError(path)
        return data


class Mirror:
    """One coordinator, quiescent edits and a read-only transport directory."""

    def __init__(self, work, host, stack):
        self.work = work
        self.socket = host.removeprefix("unix://")
        self.queue = select.kqueue()
        stack.callback(self.queue.close)
        self.paths = {}
        self.fds = {}
        stack.callback(self.clear)
        self.base = {}
        self.pending = None
        self.lost = True
        self.dirs = ["files", "src", "repo/.git"] + [f"repo/p{i}" for i in range(8)]

    def clear(self):
        for fd in self.paths:
            os.close(fd)
        self.paths.clear()
        self.fds.clear()

    def watch(self, path):
        if path in self.fds:
            return
        if len(self.fds) >= LIMIT + len(self.dirs):
            raise ValueError("watch budget")
        fd = os.open(self.work / path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        self.paths[fd] = path
        self.fds[path] = fd
        event = select.kevent(fd, filter=select.KQ_FILTER_VNODE,
                              flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=FLAGS)
        self.queue.control([event], 0, 0)

    def children(self, directory):
        if directory == "repo/.git":
            return {"repo/.git/index"}
        names = set()
        with os.scandir(self.work / directory) as entries:
            for entry in entries:
                if len(names) >= LIMIT or not entry.is_file(follow_symlinks=False):
                    raise ValueError(entry.name)
                names.add(directory + "/" + entry.name)
        return names

    def changes(self):
        dirty, directories, replaced = set(), set(), set()
        events = self.queue.control([], LIMIT, 0)
        if self.lost or len(events) == LIMIT:
            self.clear()
            directories.update(self.dirs)
            dirty.update(self.base)
        else:
            for event in events:
                if event.flags & select.KQ_EV_ERROR:
                    raise RuntimeError(event)
                path = self.paths[event.ident]
                if path in self.dirs:
                    if event.fflags & REPLACE:
                        raise RuntimeError("fixture directory replaced")
                    directories.add(path)
                else:
                    dirty.add(path)
                    if event.fflags & REPLACE:
                        replaced.add(path)
        for path in replaced:
            fd = self.fds.pop(path)
            del self.paths[fd]
            os.close(fd)
        for directory in directories:
            self.watch(directory)
            existing = {p for p in self.base if p.startswith(directory + "/")}
            dirty.update(existing ^ self.children(directory))
        for path in sorted(dirty):
            try:
                self.watch(path)
                data = read_file(self.work / path)
            except FileNotFoundError:
                data = None
            if data != self.base.get(path):
                yield path, data

    def stage(self, batch):
        # Engine API v1.52. Digest travels separately from the immutable batch.
        temp = self.work / "next"
        temp.write_bytes(batch)
        temp.replace(self.work / "batch")
        return sha(batch).hex()

    def submit(self, batch):
        cmd = ["/tmp/apply", "mirror", self.stage(batch)]
        result = request(self.socket, "POST", "/containers/dev/exec",
                         dict(Cmd=cmd, AttachStdout=True, AttachStderr=True))
        base = "/exec/" + result["Id"]
        request(self.socket, "POST", base + "/start", dict(Detach=False, Tty=False), True)
        for _ in range(100):
            status = request(self.socket, "GET", base + "/json")
            if not status["Running"]:
                if status["ExitCode"]:
                    raise RuntimeError(status)
                return
            time.sleep(0.001)
        raise TimeoutError("workspace acknowledgement")

    def prepare(self, changes):
        # Workspace fixture v1, shared with workspace_probe.zig.
        batch = bytearray(b"WM01")
        for path, data in sorted(changes.items()):
            name = path.encode()
            before = self.base.get(path)
            size = 0xffffffff if data is None else len(data)
            batch.extend(struct.pack("<BBI", len(name), before is not None, size))
            batch.extend(bytes(32) if before is None else sha(before))
            batch.extend(name)
            if data is not None:
                batch.extend(data)
            if len(batch) > 512 * 1024:
                raise ValueError("batch budget")
        if len(changes) > LIMIT:
            raise ValueError('record budget')
        self.pending = batch, changes
        return len(batch)

    def replay(self):
        self.submit(self.pending[0])
        self.acknowledge()

    def acknowledge(self):
        for path, data in self.pending[1].items():
            if data is None:
                self.base.pop(path, None)
            else:
                self.base[path] = data
        self.pending = None

    def build(self, shell, script, *args):
        # No competing edits during a timed command. A failure leaves the
        # original batch pending until a separate barrier confirms replay.
        if self.pending or self.lost:
            raise RuntimeError("unsettled workspace")
        try:
            changes = dict(self.changes())
            if not changes:
                raise RuntimeError("missed compiler input edit")
            self.prepare(changes)
            token = self.stage(self.pending[0])
            output = shell(f"/tmp/apply mirror {token} || exit 1; " + script, *args)
            self.acknowledge()
            return output
        except Exception:
            self.lost = True
            raise

    def sync(self):
        start = time.monotonic_ns()
        total = 0
        try:
            if self.pending:
                self.replay()
            for _ in range(4):
                changes = dict(self.changes())
                self.lost = False
                if not changes:
                    return (time.monotonic_ns() - start) / 1e6, total
                total += self.prepare(changes)
                staged = time.monotonic_ns()
                self.replay()
                if len(changes) > 100:
                    print("bulk files, prepare ms, apply ms", len(changes),
                          (staged - start) / 1e6, (time.monotonic_ns() - staged) / 1e6, flush=True)
            raise RuntimeError("workspace did not settle")
        except Exception:
            self.lost = True
            raise

    def setup(self, shell):
        files = self.work / "files"
        files.mkdir()
        (self.work / "src").mkdir()
        for i in range(256):
            (files / f"f{i:03}").write_bytes(bytes([i]) * 1024)
        shell("cp helper /tmp/apply; chmod +x /tmp/apply; "
              "mkdir -p /tmp/replica/files /tmp/replica/src /tmp/replica/repo; "
              "cp -R repo/.git /tmp/replica/repo/; chmod -R u+w /tmp/replica/repo; "
              "for n in 0 1 2 3 4 5 6 7; do mkdir /tmp/replica/repo/p$n; done; "
              "cp -R files /tmp/local-files")
        print("initial barrier ms, bytes", self.sync(), flush=True)
        self.exercise(shell)
        self.measure(shell)

    def exercise(self, shell):
        leaf = self.work / "files/f000"
        original = leaf.read_bytes()
        stamp = leaf.stat()
        times = {"in-place": [], "replace": [], "noop": []}
        for turn in range(66):
            data = bytes([turn + 1]) * 1024
            target = self.work / "swap" if turn % 2 else leaf
            target.write_bytes(data)
            os.utime(target, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            if target != leaf:
                target.replace(leaf)
            elapsed, size = self.sync()
            if size != 4 + 38 + len("files/f000") + 1024:
                raise RuntimeError(("unexpected single edit transfer", turn, size))
            actual = shell("cat /tmp/replica/files/f000")
            if actual != data:
                raise RuntimeError(("stale replica", turn))
            noop, extra = self.sync()
            if extra:
                raise RuntimeError("repeated publication")
            if turn >= 6:
                times["replace" if turn % 2 else "in-place"].append(elapsed)
                times["noop"].append(noop)
        for key, values in times.items():
            print("save to ack ms", key, len(values), round(statistics.median(values), 4),
                  "p95", round(sorted(values)[(len(values)*95-1)//100], 4), flush=True)
        leaf.write_bytes(original)
        self.lost = True
        print("recovery barrier ms, bytes", self.sync(), flush=True)
        if shell("cat /tmp/replica/files/f000") != original:
            raise RuntimeError("lost history missed change")
        moved = leaf.with_name("new")
        leaf.rename(moved)
        self.prepare(dict(self.changes()))
        self.submit(self.pending[0])  # Lose acknowledgement, retry the exact batch.
        # A later host edit must survive replay of the old payload.
        moved.write_bytes(b"later")
        self.sync()
        if shell("cd /tmp/replica/files; test ! -e f000; cat new") != b"later":
            raise RuntimeError("rename")
        moved.unlink()
        leaf.write_bytes(original)
        self.sync()
        shell("cd /tmp/replica/files; test ! -e new; test -f f000")
        self.conflicts(shell)
        # Exercise a fresh coordinator after losing all watch state and base
        # data. The clean replica can be rediscovered without overwriting it.
        self.clear()
        self.base.clear()
        self.lost = True
        print("restart barrier ms, bytes", self.sync(), flush=True)

    def conflicts(self, shell):
        # Exercise bidirectional reconciliation on one fixed, disposable file.
        path = "files/shared"
        host = self.work / path
        guest = "/tmp/replica/files/shared"
        host.write_bytes(b"base")
        self.sync()
        shell(f"printf guest >{guest}")
        self.import_guest(path, shell(f"cat {guest}"))
        if host.read_bytes() != b"guest":
            raise RuntimeError("guest update lost")
        host.write_bytes(b"host")
        shell(f"printf other >{guest}")
        try:
            self.import_guest(path, shell(f"cat {guest}"))
        except Conflict:
            pass
        else:
            raise RuntimeError("concurrent changes silently merged")
        if host.read_bytes() != b"host" or shell(f"cat {guest}") != b"other":
            raise RuntimeError("conflict damaged originals")
        # Explicit resolution chooses guest. The coordinator never does this automatically.
        host.write_bytes(b"other")
        self.sync()
        shell(f"rm {guest}")
        host.write_bytes(b"keep")
        try:
            self.import_guest(path, None)
        except Conflict:
            pass
        else:
            raise RuntimeError("guest delete lost a host edit")
        if host.read_bytes() != b"keep":
            raise RuntimeError("host edit lost")
        host.write_bytes(b"other")
        self.import_guest(path, None)
        if host.exists():
            raise RuntimeError("guest deletion lost")
        shell(f"printf abc >{guest}")
        self.import_guest(path, shell(f"cat {guest}"))
        if host.read_bytes() != b"abc":
            raise RuntimeError("guest creation lost")
        host.unlink()
        self.sync()
        shell(f"test ! -e {guest}")
        print("verified guest writeback, conflicts, replay, deletion and rescan", flush=True)

    def import_guest(self, path, guest):
        host = self.work / path
        try:
            current = read_file(host)
        except FileNotFoundError:
            current = None
        base = self.base.get(path)
        if guest == base:
            return
        if current != base and current != guest:
            raise Conflict(path)
        if guest is None:
            if current is not None:
                host.unlink()
            self.base.pop(path, None)
        else:
            if current != guest:
                temp = self.work / "incoming"
                temp.write_bytes(guest)
                temp.replace(host)
            self.base[path] = guest

    def measure(self, shell):
        checks = "".join(f"{sha(bytes([i])*1024).hex()}  f{i:03}\n" for i in range(256))
        expected = (sha(checks.encode()).hex() + "  -\n").encode()
        for op, command, answer in (("stat", "stat -c %s f* | wc -l", b"256\n"),
                                    ("hash", "sha256sum f* | sha256sum", expected)):
            times = {key: [] for key in ("files", "/tmp/replica/files", "/tmp/local-files")}
            for i in range(-3, 30):
                keys = list(times)
                for root in keys[i % 3:] + keys[:i % 3]:
                    start = time.monotonic_ns()
                    if root == "/tmp/replica/files":
                        self.sync()
                    output = shell(f"cd {root}; set -o pipefail; {command}")
                    elapsed = (time.monotonic_ns() - start) / 1e6
                    if output != answer:
                        raise RuntimeError((root, op, output))
                    if i >= 0:
                        times[root].append(elapsed)
            for root, samples in times.items():
                print(op, root, "median", round(statistics.median(samples), 3),
                      "p95", round(sorted(samples)[28], 3), flush=True)


class Conflict(Exception):
    pass


def run(cli, execute, host, work, tools, program):
    shutil.copyfile(program, work / "helper")
    with ExitStack() as stack:
        dev.run(cli, execute, work, tools, Mirror(work, host, stack))
