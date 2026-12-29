"""Exercise Docker API v1.52 HostConfig.ReadonlyRootfs and Tmpfs on a disposable Wick engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(binary, home):
    env = dict(PATH=os.environ["PATH"], HOME=str(home))
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args):
        result = subprocess.run([binary, *args], cwd=home, env=env, timeout=120,
                                text=True, capture_output=True)
        if result.returncode:
            raise RuntimeError((args, result.stdout, result.stderr))
        return result.stdout

    def inspect(name):
        return json.loads(run("inspect", name))[0]

    stack = ("compose", "-p", "rootcheck")
    app = "rootcheck-app-1"
    peer = "rootcheck-peer-1"
    image = "busybox:1.37"
    (home / "compose.yaml").write_text(f"""services:
  app:
    image: {image}
    command: [sleep, "300"]
    read_only: true
    volumes: ["data:/data"]
  peer:
    image: {image}
    command: [sleep, "300"]
volumes: {{data: {{}}}}
""")
    denied = """if msg=$(touch /tmp/root-test 2>&1); then exit 1; fi
echo "$msg" | grep -i 'read-only file system'"""
    try:
        run(*stack, "up", "-d")
        first = inspect(app)
        stable = inspect(peer)["Id"]
        assert first["HostConfig"]["ReadonlyRootfs"] is True
        run("exec", app, "sh", "-ec", denied + "; echo saved >/data/check")
        run(*stack, "up", "-d")
        assert inspect(app)["Id"] == first["Id"]
        override = home / "compose.override.yaml"
        override.write_text("services: {app: {tmpfs: /tmp}}\n")
        run(*stack, "up", "-d")
        scratch = inspect(app)
        assert scratch["Id"] != first["Id"] and inspect(peer)["Id"] == stable
        assert scratch["HostConfig"]["Tmpfs"] == {"/tmp": ""}
        assert scratch["HostConfig"]["ReadonlyRootfs"] is True
        run("exec", app, "sh", "-ec", "touch /tmp/check && grep -q saved /data/check")
        override.write_text("services: {app: {tmpfs: [/tmp]}}\n")
        run(*stack, "up", "-d")
        assert inspect(app)["Id"] == scratch["Id"]
        run("exec", app, "test", "-f", "/tmp/check")
        override.write_text("services: {app: {read_only: false}}\n")
        run(*stack, "up", "-d")
        changed = inspect(app)
        assert changed["Id"] != scratch["Id"] and inspect(peer)["Id"] == stable
        assert changed["HostConfig"]["ReadonlyRootfs"] is False
        run("exec", app, "sh", "-ec", "test ! -e /tmp/check && touch /tmp/root-test && grep -q saved /data/check")
        run(*stack, "down", "-v")
        run("run", "--rm", "--read-only", image, "sh", "-ec", denied)
        run("run", "--rm", "--read-only", "--tmpfs", "/tmp", image, "touch", "/tmp/check")
        run("create", "--name", "scratch", "--tmpfs=/tmp", image, "sleep", "60")
        assert inspect("scratch")["HostConfig"]["Tmpfs"] == {"/tmp": ""}
        run("start", "scratch")
        run("exec", "scratch", "test", "!", "-e", "/tmp/check")
        run("rm", "-f", "scratch")
        run("run", "--rm", "--read-only=false", image, "touch", "/tmp/root-test")
        run("create", "--name", "checkroot", "--read-only", image, "sleep", "60")
        assert inspect("checkroot")["HostConfig"]["ReadonlyRootfs"] is True
        run("start", "checkroot")
        run("exec", "checkroot", "sh", "-ec", denied)
        run("rm", "-f", "checkroot")
    finally:
        run("engine", "stop")
    print("Verified private tmpfs, root protection, volume writes, selective recreation, run and create")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp))
