"""Verify Compose ps status filters through a disposable Wick runtime."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    root = Path(home)
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    (root / "compose.yaml").write_text(json.dumps({"services": {
        name: {"image": "alpine", "command": ["sleep", "300"]}
        for name in ("app", "db")
    }}))

    def run(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=90)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    def compose(*args, **kwargs):
        return run("compose", "-p", "ps-filter", *args, **kwargs)

    for invalid in ("status", "name=app", "source=local"):
        assert not compose("ps", "--filter", invalid, fail=True)
    try:
        run("pull", "alpine")
        compose("up", "-d")
        app, db = (compose("ps", "-q", name) for name in ("app", "db"))
        compose("up", "-d", "--quiet-build", "--quiet-pull")
        assert set(compose("ps", "--quiet").splitlines()) == {app, db}
        assert compose("ps", "-q", "--quiet=false") == compose("ps")
        compose("stop", "-t", "0", "db")
        assert compose("ps", "--filter", "status=exited", "-q") == db
        assert compose("ps", "--dry-run", "--filter=status=exited", "-q") == db
        assert compose("--dry-run", "ps", "-q", "app") == app
        assert set(compose("ps", "-aq").splitlines()) == {app, db}
        assert compose("ps", "-a", "--filter=status=running", "-q") == app
        assert compose("ps", "--filter=status=exited", "--services") == "db"
        assert json.loads(compose("ps", "--filter=status=exited", "--format", "json"))["ID"] == db[:12]
        assert json.loads(compose("ps", "--no-trunc", "--filter=status=exited",
                                  "--format", "json"))["ID"] == db
        assert not compose("ps", "--filter=status=exited", "-q", "app")
        assert set(compose("ps", "--status=running", "--filter=status=exited", "-q").splitlines()) == {app, db}
        assert compose("ps", "--filter=status=running", "--filter=status=exited", "-q") == db
        assert not compose("ps", "-aq", "--filter=status=unknown")
        assert compose("ps", "--filter=", "-q") == app
        compose("up", "-d", "--force-recreate", "db")
        new_db = compose("ps", "--filter=status=running", "-q", "db")
        assert new_db and new_db != db
        compose("down", "-t", "0")
        assert not compose("ps", "-aq", "--filter=status=running")
    finally:
        run("engine", "stop")
