"""Exercise socket activation and cache reuse with a disposable Wick pool and builder disk."""
import argparse
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time

import buildkit_test


def invalid_inputs(args, root):
    bad = root / "bogus"
    bad.write_bytes(b"invalid")
    result = subprocess.run([args.launcher, "provision", root / "disk", "--archive", bad],
                            capture_output=True, timeout=5)
    assert result.returncode and b"InvalidReleaseDigest" in result.stderr, result.stderr
    assert not (root / "disk").exists() and not (root / "disk.qemu-x86_64").exists()
    public = root / "public"
    public.mkdir()
    public.chmod(0o755)
    result = subprocess.run([args.launcher, args.kernel, args.disk, public / "socket"],
                            capture_output=True, timeout=5)
    assert result.returncode != 0 and b"PrivateStateRequired" in result.stderr, result.stderr
    assert not (public / "socket").exists()


def run(args, root):
    if not __debug__:
        raise RuntimeError("run this acceptance test with Python assertions enabled")
    invalid_inputs(args, root)
    name = "wick-" + secrets.token_hex(4)
    endpoint = root / "buildkit.sock"
    log = root / "builder.log"
    os.environ.pop("DOCKER_CONTEXT", None)
    os.environ.pop("BUILDKIT_HOST", None)
    os.environ.update(DOCKER_HOST="unix://" + args.socket, BUILDX_BUILDER=name,
                      BUILDX_CONFIG=str(root / "buildx"), DOCKER_BUILDKIT="1")
    command = [args.launcher, args.kernel, args.disk, endpoint, "3"]

    def docker(*argv):
        return subprocess.check_output(["docker", *argv], cwd=root, stderr=subprocess.STDOUT,
                                       timeout=90, text=True)

    def wait_for(marker, count=1):
        for _ in range(300):
            if proc.poll() is not None:
                raise RuntimeError(log.read_text())
            if log.read_text().count(marker) >= count:
                return
            time.sleep(0.1)
        raise TimeoutError(log.read_text())

    with log.open("wb") as output:
        proc = subprocess.Popen(command, stderr=output)
        try:
            wait_for("BUILDKIT_HOST=")
            assert "builder ready" not in log.read_text()
            other = subprocess.run([*command[:3], root / "other.sock"], capture_output=True, timeout=5)
            assert other.returncode != 0 and b"WouldBlock" in other.stderr, other.stderr
            docker("buildx", "create", "--name", name, "--driver", "remote",
                   "--driver-opt", "default-load=true", "--bootstrap", "unix://" + str(endpoint))
            buildkit_test.run(args.socket, name, root, args.registry)
            tag = "wick-probe/" + name
            context = root / "stock"
            context.mkdir()
            (context / "marker").write_text(name)
            recipe = "FROM scratch\nCOPY marker /marker\n"
            if args.registry:
                base = "FROM alpine@sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a"
                recipe = (base + " AS build\nCOPY marker /marker\n"
                          "RUN --mount=type=cache,target=/cache sleep 5 && cp /marker /cache/value "
                          "&& cp /cache/value /built\n"
                          + base + "\nCOPY --from=build /built /built\nENTRYPOINT [\"/bin/cat\", \"/built\"]\n")
            (context / "Dockerfile").write_text(recipe)
            build = ["build", "--progress=plain", "-t", tag, "./stock"]
            cold = docker(*build)
            assert name in cold, cold
            before = docker("image", "inspect", "-f", "{{.Id}}", tag)
            boots = log.read_text().count("builder ready")
            wait_for("BUILDKIT_HOST=", boots + 1)
            warm = docker(*build)
            assert "CACHED" in warm, warm
            assert log.read_text().count("builder ready") > boots
            assert before == docker("image", "inspect", "-f", "{{.Id}}", tag)
            if args.prune:
                docker("builder", "prune", "--builder", name, "-af")
                assert docker("buildx", "du").split()[-1] == "0B"
            if args.registry:
                assert docker("run", "--rm", "--pull", "never", tag) == name
            # Keep a half-open client on the forwarding path at shutdown.
            with socket.socket(socket.AF_UNIX) as peer:
                peer.connect(str(endpoint))
                peer.sendall(b"PRI * HTTP/2.0")
                time.sleep(0.5)
                proc.terminate()
                assert proc.wait(timeout=35) == 0
        except subprocess.CalledProcessError as err:
            print(err.output)
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=35)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise
            print(log.read_text())
        assert proc.returncode == 0 and not endpoint.exists()
        print("verified disk lock, activation, stock build, idle restart and persistent cache")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket", help="disposable Wick Engine socket path")
    parser.add_argument("disk", help="disposable builder disk path")
    parser.add_argument("--launcher", default="zig-out/libexec/wick-builder")
    parser.add_argument("--kernel", default="zig-out/kernel-builder/Image")
    parser.add_argument("--registry", action="store_true", help="also test Alpine and a long RUN")
    parser.add_argument("--prune", action="store_true", help="remove all unused cache on this disk")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(parser.parse_args(), Path(directory))
