"""Check idle stdin, EOF, restart and recreation in a disposable Wick VM."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    env = dict(PATH=os.environ["PATH"], HOME=tmp)

    def run(*args, data=None):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=90,
                                capture_output=True, text=True, input=data)
        if result.returncode:
            raise RuntimeError((args, result.returncode, result.stderr))
        return result.stdout

    def inspect(name):
        return json.loads(run("inspect", name))[0]

    def check(name, retries=None):
        time.sleep(.4)
        obj = inspect(name)
        assert obj["Config"]["OpenStdin"] and not obj["Config"]["Tty"]
        assert obj["State"]["Running"] and not obj["State"]["Restarting"], obj["State"]
        if retries is not None:
            assert obj["RestartCount"] == retries, obj["RestartCount"]
        return obj["Id"]

    file = Path(tmp) / "compose.yaml"
    file.write_text("""name: inputtest
services:
  frontend:
    image: busybox:1.37
    container_name: reader
    stdin_open: true
    restart: always
    command: ["sh", "-c", "if ! test -f /tmp/once; then touch /tmp/once; exit 1; fi; echo ready; exec cat"]
""")
    try:
        run("compose", "up", "-d")
        for _ in range(60):
            if "ready" in run("logs", "reader"):
                break
            time.sleep(.1)
        first = check("reader", 1)
        run("compose", "up", "-d")
        assert check("reader", 1) == first
        run("stop", "reader")
        run("start", "reader")
        assert check("reader") == first
        run("compose", "down")
        run("run", "-di", "--name", "idle", "busybox:1.37", "cat")
        check("idle")
        run("stop", "idle")
        run("run", "-d", "--name", "closed", "busybox:1.37", "cat")
        time.sleep(.5)
        assert inspect("closed")["State"]["Status"] == "exited"
        assert run("run", "--rm", "-i", "busybox:1.37", "cat", data="wick\n") == "wick\n"
        print("Open stdin, automatic retry, resume, detached CLI and EOF passed")
    finally:
        run("engine", "stop")
