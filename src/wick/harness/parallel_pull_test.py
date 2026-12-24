"""Exercise stock Compose pull against a disposable Wick engine, without starting services."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def exercise(home, wick):
    env = {"HOME": str(home), "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
    plugins = home / ".docker/cli-plugins"
    plugins.mkdir(parents=True)
    (plugins / "docker-compose").symlink_to("/opt/homebrew/bin/docker-compose")
    images = ("alpine:latest", "busybox:latest", "hello-world:latest")
    (home / "compose.yaml").write_text("services:\n" + "".join(
        f"  test{i}:\n    image: {image}\n" for i, image in enumerate(images)))

    def run(*args):
        return subprocess.run(args, cwd=home, env=env, check=True, timeout=90,
                              text=True, stdout=subprocess.PIPE).stdout

    docker = ("docker", "--context", "wick")
    try:
        run(wick, "docker", "setup")
        for phase in ("cold", "warm"):
            start = time.monotonic()
            run(*docker, "compose", "-p", "parallel", "pull")
            print(phase, round(time.monotonic() - start, 2), "seconds", flush=True)
            for image in images:
                run(*docker, "image", "inspect", image)
    finally:
        try:
            print(run(wick, "engine", "logs")[-1200:])
        finally:
            run(wick, "engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(directory), Path(sys.argv[1]).resolve())
