"""Managed BuildKit v0.26.2 AMD64 emulation and native ARM64 regression."""
import os
from pathlib import Path
import socket
import subprocess
import time
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    root = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp, BUILDX_NO_DEFAULT_ATTESTATIONS="1")

    def run(*args):
        result = subprocess.run([wick, *args], cwd=root, env=env, capture_output=True,
                                text=True, timeout=180)
        if result.returncode:
            raise RuntimeError((args, result.stdout, result.stderr))
        return result.stdout + result.stderr

    if len(sys.argv) > 2:
        subprocess.run([sys.executable, wick.parent.parent / "libexec/builder_disk.py",
                        root / ".wick/cache.ext4", "--archive", Path(sys.argv[2]).resolve(),
                        "--gib", "2"], check=True)
    (root / "Dockerfile").write_text("""FROM alpine:3.22 AS build
ARG TARGETARCH
RUN mkdir /result && /bin/sh -c 'uname -m | tee /result/machine' && echo "$TARGETARCH" >/result/target
FROM scratch
COPY --from=build /result /
""")
    try:
        run("buildx", "create", "ci", "--use", "--bootstrap")
        report = run("buildx", "inspect", "--bootstrap")
        assert "linux/amd64" in report and "linux/arm64" in report, report
        args = ("buildx", "build", "--platform", "linux/amd64,linux/arm64", "--progress=plain")
        run(*args, "--output=type=local,dest=first", ".")
        run("engine", "stop")
        disk = root / ".wick/cache.ext4"
        inode = disk.stat().st_ino
        emulator = root / ".wick/cache.ext4.qemu-x86_64"
        with emulator.open("r+b") as binary:
            binary.write(b"bad!")
        address = root / ".wick/check.sock"
        prefix = wick.parent.parent
        with subprocess.Popen([prefix / "libexec/wick-builder", prefix / "share/wick/builder.Image",
                               disk, address], env=env, stderr=subprocess.PIPE, text=True) as helper:
            try:
                for _ in range(100):
                    if address.exists() or helper.poll() is not None:
                        break
                    time.sleep(0.05)
                with socket.socket(socket.AF_UNIX) as client:
                    client.settimeout(5)
                    client.connect(str(address))
                    _, log = helper.communicate(timeout=10)
                assert helper.returncode and "InvalidEmulator" in log, log
            finally:
                if helper.poll() is None:
                    helper.kill()
        emulator.unlink()
        result = run(*args, "--output=type=local,dest=second", ".")
        assert disk.stat().st_ino == inode and "CACHED" in result, result
        for dest in ("first", "second"):
            for arch, machine in (("arm64", "aarch64"), ("amd64", "x86_64")):
                output = root / dest / ("linux_" + arch)
                assert (output / "machine").read_text().strip() == machine
                assert (output / "target").read_text().strip() == arch
    except Exception:
        for path in (root / ".wick").glob("*builder*.log"):
            print(path.read_text(errors="replace")[-1400:])
        raise
    finally:
        run("engine", "stop")
