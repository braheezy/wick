"""Docker CLI 29.10.2 SystemInfo and SystemVersion against a disposable managed VM."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = Path(home, ".docker/config.json")
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args):
        return subprocess.check_output(args, cwd=home, env=env, timeout=90, text=True).strip()

    def info(*prefix):
        return json.loads(run(*prefix, "info", "--format", "{{json .}}"))

    def verify(cpus, gib):
        release = run(wick, "compose", "version", "--short")
        for prefix in (("docker", "--context", "wick"), ("docker", "--host", socket), (wick,)):
            data = info(*prefix)
            assert data["Name"] == "wick" and data["Driver"] == "wick", data
            assert data["NCPU"] == cpus and data["MemTotal"] == gib << 30, data
            assert data["ServerVersion"] == release, data
            assert run(*prefix, "version", "--format", "{{.Server.Version}}") == release

    try:
        run(wick, "docker", "setup")
        socket = run(wick, "engine", "socket")
        assert socket.startswith("unix://" + home + "/")
        verify(2, 8)
        assert info(wick)["Images"] == 0
        run(wick, "engine", "config", "--cpus", "4", "--memory", "4G")
        verify(2, 8)
        run(wick, "engine", "restart")
        verify(4, 4)
        run(wick, "run", "-d", "--name", "active", "busybox:1.37", "sleep", "120")
        run(wick, "create", "--name", "pending", "busybox:1.37", "true")
        run(wick, "tag", "busybox:1.37", "local/alias:test")
        data = info(wick)
        assert data["Images"] == 1 and data["Containers"] == 2, data
        assert data["ContainersRunning"] == 1 and data["ContainersStopped"] == 1, data
        run(wick, "pause", "active")
        data = info(wick)
        assert data["ContainersPaused"] == 1 and data["ContainersRunning"] == 0, data
        run(wick, "unpause", "active")
        run(wick, "rm", "-f", "active", "pending")
        assert info(wick)["Containers"] == 0
        run(wick, "image", "prune", "-af")
        assert info(wick)["Images"] == 0
    finally:
        run(wick, "engine", "stop")
