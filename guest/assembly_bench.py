"""Go 1.27.5 cmd/asm workload. Run through scale_bench.py --assemble."""
import hashlib
import os
import re
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

CASES = ("noop", "edit", "rename", "delete", "recover")
TOOL = "a65bea74daac99f7683f282b6384550bbb1c90c716b461ab00527e94375b165b"


def source(symbol, value):
    padding = " " if len(str(value)) == 1 else ""
    return f"TEXT ·{symbol}(SB),4,$0-0\n MOVD ${value}, R0{padding}\n RET\n"


def edit(root, step):
    if step == 0:
        (root / "a.s").write_text(source("a", 0))
        (root / "b.s").write_text(source("b", 1))
        (root / "c.s").write_text('#include "value.h"\n' + source("c", "VALUE"))
        (root / "value.h").write_text("#define VALUE 7\n")
        return
    case = CASES[(step - 1) % len(CASES)]
    if case == "edit":
        path = root / "a.s"
        if step in (7, 17):
            tmp = path.with_suffix(".saving")
            tmp.write_text(source("a", step))
            tmp.replace(path)
        else:
            old = path.stat()
            path.write_text(source("a", step))
            os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns))
        return 1
    elif case == "rename":
        first, second = root / "b.s", root / "moved.s"
        if first.exists():
            first.rename(second)
        else:
            second.rename(first)
        return 2
    elif case == "delete":
        (root / "value.h").unlink()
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


def expected_mask(step, delta):
    if not delta or step in (0, 1, 12, 18, 21, 22) or step % 5 == 0:
        return 15
    return (0, 1, 2, 8, 8)[(step - 1) % 5]


def clean(root, env, asm):
    digest = hashlib.sha256()
    for name in ("a.s", "b.s" if (root / "b.s").exists() else "moved.s", "c.s"):
        out = root / "clean.o"
        out.unlink(missing_ok=True)
        result = subprocess.run([asm, "-trimpath", f"{root}=>/src", "-I", root, "-p", "sample",
                                 "-o", out, root / name], cwd=root, env=env, capture_output=True, timeout=5)
        if result.returncode:
            if result.returncode != 1 or name != "c.s" or b"value.h" not in result.stderr:
                raise RuntimeError(result.stderr)
            return 1, bytes(32).hex()
        digest.update(hashlib.sha256(out.read_bytes()).digest())
    return 0, digest.hexdigest()


def verify(line, step, expected):
    match = re.fullmatch(r"(\d+) (\d+) (\d+) ([0-9a-f]{64})", line.partition("] object ")[2].strip())
    if not match or int(match[1]) != step:
        raise RuntimeError("malformed or stale assembly report")
    actual = (int(match[2]), int(match[3]), match[4])
    if actual != expected:
        raise RuntimeError(f"assembly {step}: {actual} expected {expected}")
    return actual[1]


def run(trial, policies):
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
            edit(root, step)
            # The lifecycle harness coalesces one extra edit into its last
            # recovery generation before publishing the notification.
            if step == 22:
                edit(root, 23)
            status, digest = clean(root, env, Path(tools) / "asm")
            if status != int(step % 5 == 4):
                raise RuntimeError("unexpected reference failure")
            misses = {0: 3, 1: 3, 22: 2}.get(step, int(step % 5 != 1))
            references.append((status, misses, digest))
        for policy in policies:
            trial(policy, (tool, references))
