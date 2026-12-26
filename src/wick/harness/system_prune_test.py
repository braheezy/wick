"""Exercise Docker system prune only against a disposable Wick engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False, answer=""):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                input=answer, capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    try:
        run("network", "create", "team-dev")
        run("engine", "restart")
        socket = run("engine", "socket").strip()
        assert socket.startswith("unix://" + tmp + "/"), socket

        def prune(age, fail=False):
            return run("system", "prune", "-af", "--filter", "until=" + age, fail=fail)

        image = "busybox:1.37"
        run("volume", "create", "data")
        run("run", "-d", "--network", "team-dev", "--name", "keep", image, "sleep", "120")
        pending = run("create", "--name", "pending", image, "true").strip()
        run("run", "--name", "done", image, "true")
        prune("garbage", fail=True)
        prune("120h")
        run("inspect", "pending")
        run("inspect", "done")
        run("network", "inspect", "team-dev")
        deleted = prune("0s")
        assert pending in deleted
        run("inspect", "pending", fail=True)
        run("inspect", "done", fail=True)
        run("network", "inspect", "team-dev")
        run("image", "inspect", image)
        run("exec", "keep", "true")
        run("run", "--rm", "--name", "pending", image, "true")
        run("rm", "-f", "keep")
        prune("120h")
        run("network", "inspect", "team-dev")
        deleted = prune("0s")
        assert "team-dev" in deleted
        run("image", "inspect", image, fail=True)
        run("network", "inspect", "team-dev", fail=True)
        run("volume", "inspect", "data")
        prune("0s")
        assert "Named volumes kept" in run("system", "prune", "-f")
        assert "Volume disk" in run("system", "df")
        assert "data" in run("system", "df", "-v")
        disk = json.loads(run("system", "df", "--format", "json"))["VolumeDisk"]
        assert disk["Capacity"] >= disk["Available"] > 0
        assert "Cancelled" in run("volume", "prune", "-a", answer="n\n")
        run("volume", "inspect", "data")
        run("volume", "prune", "-f", "--filter", "all=true", fail=True)
        run("system", "prune", "--volumes", "-f")
        run("volume", "inspect", "data")
        run("volume", "prune", "-f")
        run("volume", "inspect", "data")
        assert "Removed volume  data" in run("volume", "prune", "-a", answer="yes\n")
        run("volume", "inspect", "data", fail=True)
    except Exception:
        print(run("engine", "logs")[-1200:])
        raise
    finally:
        run("engine", "stop")
