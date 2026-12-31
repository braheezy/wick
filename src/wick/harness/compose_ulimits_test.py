"""Check Docker ulimit names in a disposable managed Compose project."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
# Linux 6.12.121 fs/proc/base.c proc_pid_limits
rules = {
    "core": ("Max core file size", 0),
    "cpu": ("Max cpu time", 60),
    "data": ("Max data size", 67108864),
    "fsize": ("Max file size", 1048576),
    "locks": ("Max file locks", 100),
    "memlock": ("Max locked memory", 4096),
    "msgqueue": ("Max msgqueue size", 8192),
    "nice": ("Max nice priority", 0),
    "nofile": ("Max open files", 1024),
    "nproc": ("Max processes", 128),
    "rss": ("Max resident set", 67108864),
    "rtprio": ("Max realtime priority", 0),
    "rttime": ("Max realtime timeout", 500000),
    "sigpending": ("Max pending signals", 64),
    "stack": ("Max stack size", 8388608),
}


def verify(output):
    for name, (label, hard) in rules.items():
        row = next(line for line in output.splitlines() if line.startswith(label))
        soft = 4096 if name == "msgqueue" else hard
        assert row[len(label):].split()[:2] == [str(soft), str(hard)], row


with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    limits = {name: hard for name, (_, hard) in rules.items()}
    limits["msgqueue"] = {"soft": 4096, "hard": 8192}
    service = dict(image="busybox:1.37", command=["sleep", "120"], ulimits=limits,
                   stop_grace_period="1s", healthcheck=dict(
                       test=["CMD", "grep", "-E", "^Max msgqueue size +4096 +8192", "/proc/self/limits"],
                       interval="1s"))
    project = Path(tmp) / "compose.yaml"
    project.write_text(json.dumps({"services": {"app": service}}))

    def run(*args):
        return subprocess.check_output([binary, *args], cwd=tmp, env=env, text=True, timeout=60)

    def compose(*args):
        return run("compose", "-p", "trial", *args)

    def inspect():
        return json.loads(run("inspect", "trial-app-1"))[0]

    try:
        run("engine", "start")
        run("pull", "busybox:1.37")
        compose("up", "--wait", "--wait-timeout", "15")
        info = inspect()
        assert {v["Name"] for v in info["HostConfig"]["Ulimits"]} == rules.keys()
        for pid in ("1", "self"):
            verify(compose("exec", "-T", "app", "cat", f"/proc/{pid}/limits"))
        verify(compose("run", "--rm", "-T", "app", "cat", "/proc/self/limits"))
        compose("up", "-d")
        assert inspect()["Id"] == info["Id"]
        limits["locks"] = 80
        rules["locks"] = ("Max file locks", 80)
        project.write_text(json.dumps({"services": {"app": service}}))
        compose("up", "--wait", "--wait-timeout", "15")
        assert inspect()["Id"] != info["Id"]
        verify(compose("exec", "-T", "app", "cat", "/proc/1/limits"))
        compose("down", "-t", "1")
    except Exception:
        print(run("engine", "logs")[-1200:])
        raise
    finally:
        run("engine", "stop")
