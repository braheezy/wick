"""Go 1.27.5 cmd/asm workload. Run through scale_bench.py --assemble."""
import hashlib
import os
import re
import stat
import time
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

CASES = ("noop", "edit", "rename", "delete", "recover")
TOOL = "a65bea74daac99f7683f282b6384550bbb1c90c716b461ab00527e94375b165b"


def source(symbol, value):
    padding = " " if len(str(value)) == 1 else ""
    return f"TEXT ·{symbol}(SB),4,$0-0\n MOVD ${value}, R0{padding}\n RET\n"


EXTRA = 96
ALL_UNITS = (1 << (3 + EXTRA)) - 1
HEADER_UNITS = 4 | (127 << (3 + EXTRA - 7))
EDIT_IDS = (0, 31, 55, 88, 17)


HOOKS = {2: "hash", 5: "asm", 8: "asm", 9: "hash", 12: "hash",
         13: "asm", 14: "hash", 16: "hash", 20: "asm"}


def conflicts(step):
    return 3 if step == 16 else int(step in HOOKS)


BATCH_MAX = 16 * 1024
BATCH_FAULTS = {2: "missing", 5: "stale", 8: "malformed", 9: "corrupt"}


def read_input(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= 8192:
            raise ValueError("invalid batch input")
        data = os.read(fd, 8193)
        if len(data) != info.st_size:
            raise ValueError("short batch input")
        return data
    finally:
        os.close(fd)


def prepare_batch(root, version, fault=None):
    # Only the single editor packs, inside its odd (uncommitted) epoch.
    marker = bytes([version - 1])
    if version % 2 or read_input(root / ".epoch") != marker:
        raise RuntimeError("no active batch edit")
    moved = not (root / "b.s").exists()
    names = ["a.s", "moved.s" if moved else "b.s", "c.s", "value.h"]
    names.extend(f"extra{i}.s" for i in range(EXTRA))
    data = bytearray(b"B1")
    data.extend((version, moved))
    for name in names:
        try:
            source_bytes = read_input(root / name)
        except FileNotFoundError:
            if name != "value.h":
                raise
            source_bytes = b""
        size = len(source_bytes)
        if len(data) + 2 + size > BATCH_MAX:
            data.clear()
            break
        data.extend(size.to_bytes(2, "little"))
        data.extend(source_bytes)
    if read_input(root / ".epoch") != marker:
        raise RuntimeError("writer changed during batch preparation")
    if not data:
        # An empty commitment cannot authorize an older file left on disk.
        return b"", 0
    if fault == "stale":
        data[2] -= 2
    elif fault == "malformed":
        data.pop()
    digest = hashlib.sha256(data).digest()
    if fault == "corrupt":
        data[-1] ^= 1
    path = root / ".retry"
    if fault == "missing":
        path.unlink(missing_ok=True)
        return digest, 0
    tmp = root / ".retry.next"
    tmp.write_bytes(data)
    tmp.replace(path)
    return digest, len(data)


def epoch(root, value, digest=b""):
    tmp = root / ".epoch.next"
    tmp.write_bytes(bytes([value]) + digest)
    tmp.replace(root / ".epoch")


def inject(root, step, attempt, revert=False, batch=None):
    if not 0 <= attempt < conflicts(step):
        raise RuntimeError("unexpected concurrent edit")
    version = step * 8 + 2 * attempt
    epoch(root, version + 1)
    if batch in ("delayed", "parkdelay") and step in (5, 14):
        time.sleep(.008)
    if step in (8, 14):
        (root / "value.h").unlink()
    elif step in (9, 13):
        # Restore the exact generation 10 header after c.s has failed.
        value = 10 if revert and step == 13 else step + 30
        (root / "value.h").write_text(f"#define VALUE {value}\n")
    elif step in (5, 12):
        tmp = root / ".save"
        tmp.write_text(source("a", step + 30))
        tmp.replace(root / "a.s")
    else:
        with (root / "a.s").open("r+b") as f:
            # Revert a.s on the final rejected attempt before exhaustion.
            value = 14 if revert and step == 16 and attempt == 2 else step + 30 + attempt
            f.write(source("a", value).encode())
            f.truncate()
    if batch and attempt + 1 < 3:
        start, cpu = time.monotonic_ns(), time.thread_time_ns()
        fault = BATCH_FAULTS.get(step) if batch in ("faults", "parkfault") else None
        digest, size = prepare_batch(root, version + 2, fault)
        epoch(root, version + 2, digest)
        return size, time.monotonic_ns() - start, time.thread_time_ns() - cpu
    epoch(root, version + 2)
    return 0, 0, 0


def edit(root, step, graph=False, recovery=False, stress=False):
    if recovery and step in (3, 13):
        (root / "value.h").unlink()
        return 8
    if recovery and step in (4, 14):
        (root / "a.s").write_text(source("a", step))
        return 1
    if step == 0:
        if graph:
            for i in range(EXTRA):
                text = source(f"unit{i}", 0)
                if i >= EXTRA - 7:
                    text = '#include "value.h"\n' + source(f"unit{i}", "VALUE")
                (root / f"extra{i}.s").write_text(text)
        (root / "a.s").write_text(source("a", 0))
        (root / "b.s").write_text(source("b", 1))
        (root / "c.s").write_text('#include "value.h"\n' + source("c", "VALUE"))
        (root / "value.h").write_text("#define VALUE 7\n")
        return
    case = CASES[(step - 1) % len(CASES)]
    if case == "edit":
        index = EDIT_IDS[step // 5] if graph else None
        path = root / (f"extra{index}.s" if graph else "a.s")
        symbol = f"unit{index}" if graph else "a"
        if step in (7, 17):
            tmp = path.with_suffix(".saving")
            tmp.write_text(source(symbol, step))
            tmp.replace(path)
        else:
            old = path.stat()
            path.write_text(source(symbol, step))
            os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns))
        return 4 if graph else 1
    elif case == "rename":
        first, second = root / "b.s", root / "moved.s"
        if first.exists():
            first.rename(second)
        else:
            second.rename(first)
        return 2
    elif case == "delete":
        (root / "value.h").unlink(missing_ok=stress and step == 9)
        return 8
    elif case == "recover":
        (root / "value.h").write_text(f"#define VALUE {step}\n")
        return 8
    return 0


def notification(step, changes, previous):
    # Keep the independent lifecycle wake even when the dependency
    # notification is dropped or repeated. A zero slot requests a rescan.
    if step == 12:
        return bytes(32)
    if step == 18:
        return previous
    mask = 0
    for change in changes:
        mask |= change
    return bytes((ord("D"), step - 1, step, mask)) + bytes(28)


def expected_mask(step, delta, graph=False, reuse=None):
    if reuse is not None:
        if step in (3, 13):
            return 8
        if step in (4, 14):
            return 1 if reuse else 15
        if reuse and step in (5, 10, 20):
            return 8
    if not delta or step in (0, 1, 12, 18, 21, 22) or step % 5 == 0:
        return 15
    return (0, 4 if graph else 1, 2, 8, 8)[(step - 1) % 5]


def clean(root, env, asm, graph=False):
    digest = hashlib.sha256()
    names = ["a.s", "b.s" if (root / "b.s").exists() else "moved.s", "c.s"]
    if graph:
        names.extend(f"extra{i}.s" for i in range(EXTRA))
    failed = 0
    for name in names:
        out = root / "clean.o"
        out.unlink(missing_ok=True)
        result = subprocess.run([asm, "-trimpath", f"{root}=>/src", "-I", root, "-p", "sample",
                                 "-o", out, root / name], cwd=root, env=env, capture_output=True, timeout=5)
        if result.returncode:
            if result.returncode != 1 or not (root / name).read_bytes().startswith(b'#include "value.h"') or b"value.h" not in result.stderr:
                raise RuntimeError(result.stderr)
            if not graph:
                return 1, bytes(32).hex()
            failed += 1
            digest.update(bytes(32))
            continue
        digest.update(hashlib.sha256(out.read_bytes()).digest())
    if failed not in (0, 8):
        raise RuntimeError("incomplete shared dependency failure")
    return int(bool(failed)), digest.hexdigest()


def discarded_units(step, attempt, selective):
    # Independent schedule oracle. Before the hook, step 9 still lacks
    # value.h, step 14 edits only a.s and step 16 starts with a no-op.
    if not 0 <= attempt < conflicts(step):
        raise RuntimeError("unexpected discarded attempt")
    if attempt:
        return 1 if selective else ALL_UNITS
    if step == 14:
        return 1
    return scheduled_units(step, recovery=True)


def rebuilt(step, recovery=False, stress=False, selective=False):
    if selective and step in HOOKS and step != 16:
        # Include both the writes before rejection and the injected edit.
        # At 13 the bytes revert, but all consumers were attempted.
        injected = HEADER_UNITS if step in (8, 9, 13, 14) else 1
        return discarded_units(step, 0, True) | injected
    if stress and (step in HOOKS or step == 17):
        return ALL_UNITS
    return scheduled_units(step, recovery)


def scheduled_units(step, recovery):
    if recovery and step in (3, 4, 13, 14):
        return HEADER_UNITS | int(step in (4, 14))
    if step <= 1:
        return ALL_UNITS
    if step % 5 == 2:
        return (1 << (3 + EDIT_IDS[step // 5])) | (2 if step == 22 else 0)
    if step % 5 == 3:
        return 2
    if step % 5 == 1:
        return 0
    return HEADER_UNITS


def verify(line, step, expected):
    match = re.fullmatch(r"(\d+) (\d+) (\d+) ([0-9a-f]{64})", line.partition("] object ")[2].strip())
    if not match or int(match[1]) != step:
        raise RuntimeError("malformed or stale assembly report")
    actual = (int(match[2]), int(match[3]), match[4])
    if actual != expected:
        raise RuntimeError(f"assembly {step}: {actual} expected {expected}")
    return actual[1]


def run(trial, policies, graph=False, recovery=False, stress=False, revert=False):
    env = dict(os.environ, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0", GOTOOLCHAIN="local",
               GOFLAGS="", GOENV="off", GOPROXY="off")
    with TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        env["GOCACHE"] = str(root / "cache")
        version, tools = subprocess.check_output(["go", "env", "GOVERSION", "GOTOOLDIR"],
                                                 env=env, text=True).splitlines()
        if version != "go1.27.5":
            raise RuntimeError("assemble requires Go 1.27.5")
        tool = root / "asm-linux"
        subprocess.run(["go", "build", "-trimpath", "-ldflags=-s -w", "-o", tool, "cmd/asm"],
                       env=env, check=True, timeout=120)
        if hashlib.sha256(tool.read_bytes()).hexdigest() != TOOL:
            raise RuntimeError("unexpected ARM64 assembler digest")
        references = []
        for step in range(23):
            edit(root, step, graph, recovery, stress)
            if stress:
                for attempt in range(conflicts(step)):
                    inject(root, step, attempt, revert)
            # The lifecycle harness coalesces one extra edit into its last
            # recovery generation before publishing the notification.
            if step == 22:
                edit(root, 23, graph)
            status, digest = clean(root, env, Path(tools) / "asm", graph)
            failed = step % 5 == 4 or (recovery and step in (3, 13))
            if stress:
                failed = step in (3, 4, 8, 14, 19)
            if status != int(failed):
                raise RuntimeError("unexpected reference failure")
            misses = {0: 3, 1: 3, 22: 2}.get(step, int(step % 5 != 1))
            references.append((status, bin(rebuilt(step, recovery, stress)).count("1") if graph else misses, digest))
        for policy in policies:
            trial(policy, (tool, references))
