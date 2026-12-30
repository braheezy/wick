"""Verify explicit platform pulls with Wick and Docker on a disposable engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])

    def run(*args, fail=False, environment=env):
        result = subprocess.run(args, cwd=home, env=environment, timeout=180,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    image = "alpine:latest"
    try:
        run(wick, "image", "pull", "--platform", "linux/arm64", image)
        socket = run(wick, "engine", "socket")
        docker = ("docker", "-H", socket)
        original, = json.loads(run(*docker, "image", "inspect", image))
        assert (original["Os"], original["Architecture"]) == ("linux", "arm64")
        for prefix in ((wick,), docker):
            run(*prefix, "image", "pull", image, "--platform=linux/arm64/v8")
            run(*prefix, "image", "pull", "--platform=linux/amd64", image, fail=True)
            run(*prefix, "image", "pull", "--platform=linux/arm64/v9", image, fail=True)
            after, = json.loads(run(*prefix, "image", "inspect", image))
            assert after["Id"] == original["Id"]
            run(*prefix, "image", "pull", image,
                environment=dict(env, DOCKER_DEFAULT_PLATFORM="linux/arm64"))
        run(wick, "pull", "--platform=linux/arm64", image)
        assert run(wick, "run", "--rm", "--pull=never", image, "uname", "-m") == "aarch64"
        assert not run(wick, "ps", "-aq")
    finally:
        run(wick, "engine", "stop")
