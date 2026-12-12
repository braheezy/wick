"""Run with zig build cache-bench. Only the disposable source is edited."""

import hashlib
import json
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile


def seed_hash(seed):
    if seed.stat().st_size != 16 * 1024 * 1024:
        raise ValueError("expected a 16 MiB ext4 seed")
    with seed.open("rb") as file:
        return hashlib.sha256(file.read(16 * 1024 * 1024)).digest()


def source_state(root):
    return {p.relative_to(root): (p.stat().st_mtime_ns, p.read_bytes())
            for p in root.rglob("*") if p.is_file()}


def replay(probe, seed, kernel, directory):
    root = directory / "source"
    package = root / "pkg0"
    package.mkdir(parents=True)
    file = package / "mod0.zig"
    file.write_bytes(b"pub const value: u32 = 3;\n")
    before = source_state(root)
    after = None
    samples = []
    released = 0
    with subprocess.Popen([probe, root, seed, kernel], stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) as vm:
        try:
            for line in vm.stdout:
                if "tree waiting for cache edit" in line:
                    if after is not None or source_state(root) != before:
                        raise ValueError("unexpected source changes before replacement")
                    replacement = directory / "next"
                    replacement.write_bytes(b"pub const value: u32 = 7;\n")
                    replacement.replace(file)
                    after = source_state(root)
                if "guest powered off and VM resources released" in line:
                    released += 1
                match = re.search(r"tree cache (\w+) total_ns=(\d+) flush_ns=(\d+)", line)
                if match:
                    samples.append((match[1], int(match[2]), int(match[3])))
                if "error:" in line or "panic" in line or "tree cache error" in line:
                    print(line.rstrip(), file=sys.stderr)
        except BaseException:
            vm.kill()
            raise
        if vm.wait() or released != 2 or after is None or source_state(root) != after:
            raise RuntimeError("cache lifecycle or source isolation failed")
    if [s[0] for s in samples] != ["cold", "hit", "hit", "changed", "full"]:
        raise ValueError(f"unexpected cache results {samples}")
    result = {}
    for name, (_, total, flush) in zip(("cold", "warm", "restart", "changed", "full"), samples):
        result[name + "_ns"] = total
        if name in ("cold", "changed"):
            result[name + "_flush_ns"] = flush
    return result


def main(probe, seed, kernel):
    original = seed_hash(seed)
    rows = []
    for _ in range(5):
        with tempfile.TemporaryDirectory() as directory:
            row = replay(probe, seed, kernel, Path(directory).resolve())
        if seed_hash(seed) != original:
            raise RuntimeError("seed changed")
        rows.append(row)
        print(json.dumps(row), flush=True)
    print(json.dumps({"medians": {k: statistics.median(r[k] for r in rows) for k in rows[0]}}))


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]), sys.argv[3])
