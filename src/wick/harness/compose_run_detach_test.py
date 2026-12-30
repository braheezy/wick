"""Verify detached Compose one-off lifecycle on a disposable managed engine."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = Path(home, ".docker/config.json")
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    Path(home, "compose.yaml").write_text("""services:
  app:
    image: busybox:1.37
    depends_on: [dep]
    command: [sleep, '300']
    stop_grace_period: 1s
  dep:
    image: busybox:1.37
    command: [sleep, '300']
    stop_grace_period: 1s
""")

    def run(*args, fail=False, timeout=90):
        result = subprocess.run([wick, *args], cwd=home, env=env, timeout=timeout,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    def inspect(container):
        return json.loads(run("inspect", container))[0]

    stack = ("compose", "-p", "detachtest")
    try:
        # Fast exits return the ID and can still be waited on. Skipping
        # dependencies must leave the service stack absent.
        short = run(*stack, "run", "-d", "--no-deps", "app", "sh", "-c", "exit 19")
        assert re.fullmatch(r"[0-9a-f]{64}", short)
        assert run("wait", short) == "19"
        assert not run(*stack, "ps", "-q", "dep")
        run("rm", short)

        # Quiet progress leaves both guest streams and the exit code intact.
        quiet = subprocess.run([wick, *stack, "--progress=plain", "run", "--quiet",
                                "--rm", "-T", "--name", "quiet-job", "app", "sh", "-c",
                                "echo output; echo warning >&2; exit 23"], cwd=home, env=env,
                               timeout=90, capture_output=True, text=True)
        assert (quiet.returncode, quiet.stdout, quiet.stderr) == (23, "output\n", "warning\n"), quiet
        run("inspect", "quiet-job", fail=True)
        quiet_dep = run(*stack, "ps", "-q", "dep")
        assert quiet_dep and inspect(quiet_dep)["State"]["Running"]

        # The job cannot finish until another client releases it.
        job = run(*stack, "run", "--detach", "-q", "--name", "job", "app", "sh", "-ec",
                  "echo started; while [ ! -f /tmp/release ]; do sleep 0.1; done; exit 17")
        assert re.fullmatch(r"[0-9a-f]{64}", job), job
        row = inspect(job)
        assert row["Id"] == job and row["Name"] == "/job"
        assert row["State"]["Running"] and not row["HostConfig"]["AutoRemove"]
        assert not run(*stack, "run", "-d", "--name", "job", "app", "true", fail=True)
        dep = run(*stack, "ps", "-q", "dep")
        assert dep == quiet_dep and inspect(dep)["State"]["Running"]
        assert not run(*stack, "ps", "-q", "app")
        run(*stack, "up", "-d")
        main = run(*stack, "ps", "-q", "app")
        assert main and main != job
        run(*stack, "up", "-d")
        assert run(*stack, "ps", "-q", "app") == main
        assert run(*stack, "ps", "-q", "dep") == dep
        assert inspect(job)["State"]["Running"]
        run(*stack, "up", "-d", "--force-recreate", "app")
        assert run(*stack, "ps", "-q", "app") != main
        assert inspect(job)["State"]["Running"]
        run("exec", job, "touch", "/tmp/release")
        assert run("wait", job) == "17"
        assert not inspect(job)["State"]["Running"]
        assert run("logs", job) == "started"
        run("rm", job)
        run("inspect", job, fail=True)

        # Auto-removal happens without retaining a client or a waiter.
        auto = run(*stack, "run", "-d", "--rm", "--no-deps", "app", "true")
        assert re.fullmatch(r"[0-9a-f]{64}", auto)
        for _ in range(60):
            if auto not in run("ps", "-aq", "--no-trunc").splitlines():
                break
            time.sleep(0.1)
        else:
            raise AssertionError("detached --rm container remained visible")
        retained = run(*stack, "run", "-d", "--no-deps", "app", "sleep", "300")
        assert inspect(retained)["State"]["Running"]
        run(*stack, "down", "--remove-orphans")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified detached one-off ID, dependency startup, retention, exit status and cleanup")
