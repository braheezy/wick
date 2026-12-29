"""Inspect effective command metadata through native Wick and stock Docker CLI."""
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

    def verify(container, entrypoint, cmd):
        argv = (entrypoint or []) + (cmd or [])
        for prefix in ((wick,), docker):
            row = json.loads(run(*prefix, "inspect", container))[0]
            assert row["Config"]["Entrypoint"] == entrypoint, row
            assert row["Config"]["Cmd"] == cmd, row
            assert row["Path"] == argv[0] and row["Args"] == argv[1:], row
            assert json.loads(run(*prefix, "inspect", "-f", "{{json .Config.Cmd}}", container)) == cmd

    try:
        run(wick, "pull", "alpine")
        docker = ("docker", "-H", run(wick, "engine", "socket"))
        defaults = json.loads(run(wick, "image", "inspect", "alpine"))[0]["Config"]
        for prefix in ((wick,), docker):
            container = run(*prefix, "create", "alpine")
            verify(container, defaults.get("Entrypoint"), defaults.get("Cmd"))
            run(*prefix, "rm", container)
            container = run(*prefix, "create", "--entrypoint=sh", "alpine", "-c",
                            "sleep 300", "two words", "", "line\nbreak")
            expected = ["-c", "sleep 300", "two words", "", "line\nbreak"]
            verify(container, ["sh"], expected)
            run(*prefix, "start", container)
            verify(container, ["sh"], expected)
            run(*prefix, "restart", "-t", "1", container)
            verify(container, ["sh"], expected)
            run(*prefix, "stop", "-t", "1", container)
            verify(container, ["sh"], expected)
            run(*prefix, "rm", container)
            container = run(*prefix, "create", "--entrypoint=", "alpine", "echo", "ok")
            verify(container, None, ["echo", "ok"])
            run(*prefix, "start", container)
            assert run(*prefix, "wait", container) == "0"
            assert run(*prefix, "logs", container) == "ok"
            run(*prefix, "rm", container)
        assert not run(wick, "ps", "-aq")
    finally:
        run(wick, "engine", "stop")
    print("Verified command inspection through both clients before start, running, restarted and stopped")
