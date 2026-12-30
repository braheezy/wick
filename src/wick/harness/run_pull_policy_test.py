"""Verify Docker run/create pull policies against a disposable managed VM."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], WICK_POLICY_TEST="synthetic")
    config = Path(home, ".docker/config.json")
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=home, env=env, timeout=120,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    def image_id(image):
        return json.loads(run("image", "inspect", image))[0]["Id"]

    alpine, busybox = "alpine:latest", "busybox:1.37"
    try:
        # An invalid policy or a local-only miss cannot create a container or pull an image.
        run("run", "--rm", "--pull=invalid", alpine, "true", fail=True)
        assert not Path(home, ".wick").exists()
        run("run", "--rm", "--pull=never", alpine, "true", fail=True)
        run("container", "create", "--pull=never", alpine, "true", fail=True)
        run("run", "-d", "--pull=never", alpine, "true", fail=True)
        run("create", "--pull=", alpine, "true", fail=True)
        assert not run("images", "-q") and not run("ps", "-aq")
        assert run("run", "--rm", "--quiet", "--pull=missing", alpine, "echo", "pulled") == "pulled"
        original = image_id(alpine)
        assert run("container", "run", "-q", "--rm", "--pull=never",
                   alpine, "echo", "--quiet") == "--quiet"
        run("run", "--rm", "--pull=never", "--secret", "id=probe,env=WICK_POLICY_TEST",
            alpine, "sh", "-ec", 'test "$(cat /run/secrets/probe)" = synthetic')
        run("run", "--rm", "-q", "--secret", "id=probe,env=WICK_POLICY_TEST", "--pull=never",
            alpine, "sh", "-ec", 'test "$(cat /run/secrets/probe)" = synthetic')

        # Deliberately put the wrong local image under a real registry tag.
        # A refresh must replace it, while missing/never must reuse it.
        run("tag", alpine, busybox)
        for policy in ("never", "missing", ""):
            run("run", "--rm", f"--pull={policy}", busybox, "test", "-f", "/etc/alpine-release")
            assert image_id(busybox) == original
        run("run", "--rm", "--pull=always", busybox, "test", "!", "-f", "/etc/alpine-release")
        refreshed = image_id(busybox)
        assert refreshed != original
        run("tag", alpine, busybox)
        container = run("run", "-d", "--pull=always", busybox,
                        "test", "!", "-f", "/etc/alpine-release")
        assert image_id(busybox) == refreshed
        assert run("wait", container) == "0"
        run("rm", container)
        run("tag", alpine, busybox)
        container = run("container", "create", "--pull=always", busybox,
                        "test", "!", "-f", "/etc/alpine-release")
        assert image_id(busybox) == refreshed
        run("start", container)
        assert run("wait", container) == "0"
        run("rm", container)
        run("tag", alpine, busybox)
        container = run("create", "--pull=missing", busybox, "test", "-f", "/etc/alpine-release")
        assert image_id(busybox) == original
        run("start", container)
        assert run("wait", container) == "0"
        run("rm", container)
        run("rmi", busybox)
        container = run("create", "--pull=missing", busybox, "true")
        assert image_id(busybox) == refreshed
        run("rm", container)
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified cache-only misses, pull-on-miss, forced refresh, aliases and secret-compatible runs")
