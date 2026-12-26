"""Run against a disposable Wick engine with a cached POSIX shell image."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

wick, image = sys.argv[1:]
script = """trap 'echo received-USR1; exit 41' USR1
trap 'echo received-USR2; exit 42' USR2
trap 'echo received-TERM; exit 43' TERM
echo ready
while :; do sleep 0.1; done"""


def run(*args):
    return subprocess.check_output([wick, *args], cwd=directory, text=True, timeout=45).strip()


def ready(count=1):
    for _ in range(50):
        if run("logs", name).count("ready") >= count:
            return
        time.sleep(0.1)
    raise AssertionError(run("logs", name))


def inspect():
    return json.loads(run("inspect", name))[0]


with tempfile.TemporaryDirectory() as directory:
    name = "signal-" + Path(directory).name
    compose = ["compose", "-p", name]
    Path(directory, "compose.yaml").write_text(json.dumps({"services": {"app": {
        "image": image, "container_name": name, "entrypoint": ["/bin/sh", "-c", script],
        "stop_signal": "SIGUSR1", "stop_grace_period": "2s"}}}))
    try:
        run(*compose, "up", "-d")
        ready()
        assert inspect()["Config"]["StopSignal"] == "SIGUSR1"
        run("restart", "-s", "USR2", "-t", "2", name)
        ready(2)
        assert "received-USR2" in run("logs", name)
        run(*compose, "restart")
        ready(3)
        assert "received-USR1" in run("logs", name)
        run(*compose, "stop")
        assert inspect()["State"]["ExitCode"] == 41, run("logs", name)
        assert inspect()["Config"]["StopSignal"] == "SIGUSR1"
    finally:
        run(*compose, "down")
    for action, extra, expected in (("create", ["-s", "TERM"], 43), ("run", ["-t", "0"], 137)):
        try:
            run(action, *(["-d"] if action == "run" else []), "--name", name,
                "--stop-signal=USR1", "--entrypoint", "/bin/sh", image, "-c", script)
            if action == "create":
                run("start", name)
            ready()
            assert inspect()["Config"]["StopSignal"] == "USR1"
            run("stop", *extra, name)
            assert inspect()["State"]["ExitCode"] == expected, run("logs", name)
        finally:
            run("rm", "-f", name)
print("Compose and Docker stop signals passed")
