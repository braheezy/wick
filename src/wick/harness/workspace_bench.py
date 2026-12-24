"""Independent writer and WR01 oracle. Only touch a fresh disposable tree."""
from hashlib import sha256
import os
from pathlib import Path
import select
from statistics import median
import subprocess
import sys
import tempfile


def fixture(root, groups, width):
    # Fixed-width ASCII names put generation order in WR01 byte order.
    manifest = bytearray(b"WR01")
    files = []
    for group in range(groups):
        directory = f"d{group:04d}"
        (root / directory).mkdir()
        manifest.extend(bytes([len(directory), 0]) + directory.encode())
        for number in range(width):
            name = f"{directory}/f{number:03d}"
            data = name.encode().ljust(1024, b".")
            (root / name).write_bytes(data)
            manifest.extend(bytes([len(name), 1]) + name.encode())
            files.append((name, len(manifest)))
            manifest.extend(sha256(data).digest())
    return manifest, files


def receive(child, tag, expected=None):
    if not select.select([child.stdout], [], [], 120)[0]:
        raise TimeoutError(tag)
    fields = child.stdout.readline(512).decode().split()
    if not fields or fields.pop(0) != tag:
        raise RuntimeError(("missing sample", tag, fields))
    if expected is not None and fields.pop(0) != sha256(expected).hexdigest():
        raise RuntimeError(("manifest mismatch", tag))
    return [int(value) for value in fields]


def run(child, root, groups, manifest, files):
    def full():
        count, size, walk, encode, mapping = receive(child, "full", manifest)
        if (count, size) != (len(files) + groups, len(manifest) + 32):
            raise RuntimeError((count, size))
        print("entries", count, "WR01 bytes", size, "full walk+hash / encode+hash / map ms",
              *(round(value / 1e6, 3) for value in (walk, encode, mapping)), flush=True)

    full()
    samples = []
    for turn in range(20):
        child.stdin.write(b"c")
        clean, = receive(child, "clean")
        name, offset = files[(turn * 7919 + 17) % len(files)]
        leaf = root / name
        before = leaf.stat()
        dest = leaf.with_name("save") if turn % 2 else leaf
        data = f"edit-{turn}".encode().ljust(1024, b"!")
        dest.write_bytes(data)
        os.utime(dest, ns=(before.st_atime_ns, before.st_mtime_ns))
        if dest != leaf:
            dest.replace(leaf)
        manifest[offset:offset + 32] = sha256(data).digest()
        child.stdin.write(b"e")
        inspect, patch, digest, decode, diff = receive(child, "edit", manifest)
        samples.append((clean, inspect, patch, digest, decode, diff,
                        digest + decode + diff, inspect + patch + digest + decode + diff))
    full()
    print("bytes index / bulk / max body / reserved state / peak RSS",
          *receive(child, "bytes"))
    labels = ("clean discovery", "edit discovery", "read+patch", "body hash",
              "verify+decode both", "diff", "manifest stages", "edit total")
    for label, values in zip(labels, zip(*samples)):
        print(label, "ms median / p95", round(median(values) / 1e6, 4),
              round(sorted(values)[18] / 1e6, 4), flush=True)
    if child.wait(timeout=10):
        raise RuntimeError(child.returncode)


if __name__ == "__main__":
    for groups, width in ((96, 48), (1000, 100)):
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="wick-measure-") as path:
            print("creating", groups * width, "files", flush=True)
            root = Path(path)
            manifest, files = fixture(root, groups, width)
            with subprocess.Popen([sys.argv[1], path], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, bufsize=0) as child:
                try:
                    run(child, root, groups, manifest, files)
                finally:
                    if child.poll() is None:
                        child.kill()
