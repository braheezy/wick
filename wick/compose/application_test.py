"""Disposable two-VM build test for stack.py --application."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def run(boot, probe, wick, staging, argv):
    if not __debug__:
        raise RuntimeError("enable Python assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel")
    parser.add_argument("seed")
    parser.add_argument("builder")
    parser.add_argument("builder_kernel")
    parser.add_argument("--archive")
    parser.add_argument("--mkfs")
    args = parser.parse_args(argv)
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        root = Path(tmp)
        # Keep Buildx state disposable even when Docker normally discovers
        # the plugin through the user's cliPluginsExtraDirs.
        plugin = shutil.which("docker-buildx")
        if plugin:
            plugins = root / "config/cli-plugins"
            plugins.mkdir(parents=True)
            (plugins / "docker-buildx").symlink_to(Path(plugin).resolve())
        (root / "store").mkdir()
        (root / "src").mkdir()
        disk = root / "data.ext4"
        shutil.copyfile(args.seed, disk)
        cache = root / "cache.ext4"
        provision = Path(__file__).resolve().parents[1] / "harness" / "builder_disk.py"
        cmd = [sys.executable, "-B", provision, cache, "--gib", "2"]
        if args.archive:
            cmd.extend(["--archive", args.archive])
        if args.mkfs:
            cmd.extend(["--mkfs", args.mkfs])
        subprocess.run(cmd, check=True, timeout=510)

        def pool(phase):
            with tempfile.TemporaryDirectory(dir=staging) as stage:
                boot([probe, stage, args.kernel], root, disk, wick, "slots=3", phase)

        endpoint = root / "buildkit.sock"
        log = root / "builder.log"
        with log.open("w") as output, subprocess.Popen(
            [args.builder, args.builder_kernel, cache, endpoint],
            stdout=output, stderr=subprocess.STDOUT,
        ) as builder:
            try:
                for _ in range(200):
                    if endpoint.is_socket():
                        break
                    if builder.poll() is not None:
                        raise RuntimeError("builder exited")
                    time.sleep(0.05)
                else:
                    raise RuntimeError("builder startup timed out")
                pool("cold")
                builder.terminate()
                assert builder.wait(timeout=30) == 0
                assert not endpoint.exists()
                assert "builder ready" in log.read_text(errors="replace")
            except BaseException:
                builder.kill()
                builder.wait()
                print(log.read_text(errors="replace")[-1800:], file=sys.stderr)
                raise
        pool("reuse")
