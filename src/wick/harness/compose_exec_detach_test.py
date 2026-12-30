"""Exercise detached Compose exec in a disposable Wick engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    root = Path(home)
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    (root / "compose.yaml").write_text(json.dumps({"services": {
        "app": {"image": "alpine:3.22", "command": ["sleep", "300"]},
    }}))

    def run(*args, timeout=90):
        return subprocess.run([wick, *args], cwd=root, env=env, text=True,
                              capture_output=True, timeout=timeout)

    def checked(*args, **kwargs):
        result = run(*args, **kwargs)
        assert result.returncode == 0, (args, result)
        return result.stdout

    def compose(*args, **kwargs):
        return checked("compose", "-p", "exec-detach", *args, **kwargs)

    def exec_result(*args, **kwargs):
        return run("compose", "-p", "exec-detach", "exec", *args, **kwargs)

    def await_marker(replica, expected):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            result = exec_result("-T", "--index", replica, "app", "cat", "/tmp/marker")
            if result.returncode == 0:
                assert result.stdout == expected, result
                return
            time.sleep(0.2)
        raise AssertionError("detached command did not complete")

    try:
        compose("up", "-d", "--scale", "app=2")
        ids = set(compose("ps", "-q").splitlines())
        assert len(ids) == 2
        compose("up", "-d", "--scale", "app=2")
        assert set(compose("ps", "-q").splitlines()) == ids

        # The command outlives the CLI, receives EOF on stdin, and keeps its
        # output private while applying the normal exec environment and cwd.
        result = exec_result("--detach", "-T", "--index", "2", "-e", "MODE=detached",
                             "-w", "/tmp", "app", "sh", "-ec",
                             'test -z "$(cat)"; echo hidden; echo hidden >&2; '
                             'sleep 10; printf "%s:%s\\n" "$MODE" "$PWD" >marker; exit 17',
                             timeout=8)
        assert (result.returncode, result.stdout, result.stderr) == (0, "", ""), result
        busy = exec_result("-T", "--index", "2", "app", "true")
        assert busy.returncode != 0, busy
        assert exec_result("-T", "app", "test", "!", "-e", "/tmp/marker").returncode == 0
        await_marker("2", "detached:/tmp\n")

        result = exec_result("-d", "app", "sh", "-c", "echo again >/tmp/marker")
        assert (result.returncode, result.stdout, result.stderr) == (0, "", ""), result
        await_marker("1", "again\n")
        attached = exec_result("--detach=false", "-T", "app", "sh", "-c", "echo attached; exit 23")
        assert (attached.returncode, attached.stdout) == (23, "attached\n"), attached

        compose("up", "-d", "--scale", "app=2", "--force-recreate")
        assert set(compose("ps", "-q").splitlines()).isdisjoint(ids)
        assert exec_result("-T", "app", "test", "!", "-e", "/tmp/marker").returncode == 0
        assert exec_result("-d", "app", "sleep", "300").returncode == 0
        compose("down", "-t", "0")
        assert not compose("ps", "-aq")
        assert exec_result("-d", "app", "true").returncode != 0
    finally:
        checked("engine", "stop")
