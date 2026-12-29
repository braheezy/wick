"""Managed Mac binds must actually validate cached reads on the shipping kernel."""
import hashlib
import mmap
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

from guest_log import check_guest_log


def check_mapped_reads(run, project):
    """An unchanged prefix must never renew stale bytes elsewhere in the file."""
    mib = 1024 * 1024
    size_mib = 96
    with (project / "mapped").open("w+b") as stream:
        stream.truncate(size_mib * mib)
        with mmap.mmap(stream.fileno(), 0) as view:
            def check(start, count):
                # Hash the output of bulk reads. sha256sum's file reads may
                # be small enough to bypass the guest cache entirely.
                output = run("exec", "reader", "sh", "-ec",
                             "set -o pipefail; dd if=/mnt/mapped bs=1M "
                             f"skip={start} count={count} 2>/dev/null | sha256sum")
                with memoryview(view)[start * mib:(start + count) * mib] as region:
                    expected = hashlib.sha256(region).hexdigest()
                assert output.split()[0] == expected, (start, count, output, expected)

            # Dirty the same mapped pages before filling the cache. Later
            # stores can escape both metadata checks and vnode events.
            positions = (16 * mib - 1, 16 * mib, 64 * mib + 7, len(view) - 1)
            for value, offset in enumerate(positions, 1):
                view[offset] = value
            check(0, size_mib)
            # Make an unchanged, post-expiry pass. A build that always
            # refills can return correct bytes but must fail below.
            time.sleep(1.1)
            check(0, size_mib)
            for offset in reversed(positions):
                view[offset] ^= 0x80
                time.sleep(1.1)
                check(0, 1)
                # End a sequential read early and reopen the file. A
                # speculative check cannot silently validate a mismatch.
                check(0, 3)
                # Continue across a boundary, then jump beyond the next
                # 64 MiB and return to a skipped location in that range.
                check(15, 2)
                check(size_mib - 1, 1)
                check(64, 1)
                check(0, size_mib)

        # The guest cached the last page with a nonzero final byte. A
        # short read must end at the new EOF, including a partial page.
        # After regrowth the discarded suffix must read back as zeros.
        tail = (size_mib - 1) * mib
        for size in (tail + 41, size_mib * mib):
            stream.truncate(size)
            time.sleep(1.1)
            output = run("exec", "reader", "sh", "-ec",
                         "set -o pipefail; dd if=/mnt/mapped bs=1M "
                         f"skip={size_mib - 1} 2>/dev/null | sha256sum")
            expected = hashlib.sha256(bytes(size - tail)).hexdigest()
            assert output.split()[0] == expected, (size, output, expected)


binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    project = home / "project"
    project.mkdir()
    data = project / "data"
    block = 1024 * 1024
    data.write_bytes(b"A" * block)
    log = home / ".wick/wick-engine.log"

    def run(*args):
        return subprocess.check_output([binary, *args], env=env, cwd=tmp, timeout=120, text=True)

    def read(name, expected):
        output = run("exec", name, "sh", "-ec",
                     "dd if=/mnt/data bs=1M count=1 2>/dev/null | head -c 4")
        assert output == expected, (name, output, expected)

    try:
        run("engine", "start")
        run("pull", "alpine")
        for name, mode in (("reader", "ro"), ("writer", "rw")):
            run("run", "-d", "--name", name, "-v", f"{project}:/mnt:{mode}",
                "alpine", "sleep", "120")
            read(name, "AAAA")
            read(name, "AAAA")
        stamp = data.stat()
        with data.open("r+b") as f:
            f.write(b"BBBB")
        os.utime(data, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        read("reader", "BBBB")
        run("exec", "writer", "sh", "-ec", "printf CCCC | dd of=/mnt/data conv=notrunc 2>/dev/null")
        read("reader", "CCCC")
        run("rm", "-f", "writer")
        read("reader", "CCCC")
        replacement = project / "new"
        replacement.write_bytes(b"D" * block)
        replacement.replace(data)
        read("reader", "DDDD")
        check_mapped_reads(run, project)
        run("rm", "-f", "reader")

        # A fresh file twice the container memory budget cannot remain
        # fully cached. Eviction must fall back to a fresh read.
        limited = home / "limited"
        limited.mkdir()
        run("run", "-d", "--name", "reader", "--memory=48m",
            "-v", f"{limited}:/mnt:ro", "alpine", "sleep", "120")
        check_mapped_reads(run, limited)
        run("rm", "-f", "reader")

        def launch(source, expected):
            output = run("run", "--rm", "-v", f"{source}:/mnt:ro", "alpine", "sh", "-ec",
                         "dd if=/mnt/data bs=1M count=1 2>/dev/null | head -c 4")
            assert output == expected, (source, output, expected)

        launch(project, "DDDD")
        launch(project, "DDDD")
        data.write_bytes(b"E" * block)
        launch(project, "EEEE")
        other = home / "other"
        other.mkdir()
        (other / "data").write_bytes(b"F" * block)
        launch(other, "FFFF")
    finally:
        run("engine", "stop")
    logs = log.read_text()
    check_guest_log(logs)
    requests = re.findall(r"project validation_requests=(\d+)", logs)
    assert requests and int(requests[-1]) >= 12, logs[-1500:]
    comparisons = re.findall(r"project comparisons=(\d+) matches=(\d+)", logs)
    assert comparisons, logs[-1500:]
    attempts, matches = map(int, comparisons[-1])
    assert 0 < matches <= attempts, comparisons
    resumes = re.findall(r"managed bind resumes=(\d+)", logs)
    assert resumes and int(resumes[-1]) >= 2, logs[-1500:]
    print("Managed bind validation requests", requests[-1], "resumes", resumes[-1],
          "comparisons", attempts, "matches", matches)
