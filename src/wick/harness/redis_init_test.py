"""Verify Redis privilege dropping on a disposable managed VM."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    try:
        run("run", "-d", "--name", "cache", "redis:alpine")
        for _ in range(100):
            if "Ready to accept connections" in run("logs", "cache"):
                break
            time.sleep(0.1)
        assert run("exec", "cache", "redis-cli", "ping").strip() == "PONG"
        status = run("exec", "cache", "cat", "/proc/1/status")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        assert all(int(uid) != 0 for uid in fields["Uid"].split()), status
        for name in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"):
            assert int(fields[name], 16) == 0, (name, fields[name])
        assert fields["NoNewPrivs"].strip() == "1"
        assert fields["Seccomp"].strip() == "2"
    except Exception:
        print(run("logs", "cache")[-1200:])
        raise
    finally:
        run("engine", "stop")
