"""Compare native Docker restart flags and lifecycle behavior through Wick."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], WICK_TEST_SECRET="fixture-secret")
    root = Path(home)
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, prefix=(wick,), code=0, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=timeout)
        if code is None:
            assert result.returncode != 0, (args, result.stdout, result.stderr)
        else:
            assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    for invalid in ("unknown", "always:2", "on-failure:-1", "on-failure:4294967296",
                    "on-failure:1_2", "on-failure:1:2", ":2"):
        run("create", "--restart", invalid, "alpine", code=None, timeout=10)
    run("run", "--rm", "--restart=always", "alpine", code=None, timeout=10)
    run("create", "-t", "--restart=unless-stopped", "alpine", code=None, timeout=10)
    assert not (root / ".wick").exists()

    def inspect(container, prefix):
        return json.loads(run("inspect", container, prefix=prefix))[0]

    def check_policy(row, name, limit=0):
        assert row["HostConfig"]["RestartPolicy"] == {"Name": name, "MaximumRetryCount": limit}, row

    def wait_for(container, prefix, predicate):
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            row = inspect(container, prefix)
            if predicate(row):
                return row
            time.sleep(0.05)
        raise AssertionError(row)

    def stop_and_check(container, prefix):
        run("stop", "-t", "0", container, prefix=prefix)
        row = wait_for(container, prefix, lambda r: r["State"]["Status"] == "exited")
        time.sleep(0.3)
        after = inspect(container, prefix)
        assert after["State"]["Status"] == "exited" and after["RestartCount"] == row["RestartCount"], after

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        for client in ((wick,), docker):
            container = run("container", "create", "--restart=invalid", "--restart", "on-failure:+2",
                            "alpine", "sh", "-ec", "echo attempt; exit 17", prefix=client)
            initial = inspect(container, client)
            check_policy(initial, "on-failure", 2)
            assert initial["State"]["Status"] == "created" and initial["RestartCount"] == 0
            run("start", container, prefix=client)
            failed = wait_for(container, client, lambda r: r["State"]["Status"] == "exited")
            assert failed["Id"] == container and failed["RestartCount"] == 2
            assert failed["State"]["ExitCode"] == 17
            assert run("logs", container, prefix=client).splitlines() == ["attempt"] * 3
            run("rm", container, prefix=client)

            for policy, name, status in (("on-failure:", "on-failure", 0), ("no", "no", 7), ("", "no", 7)):
                container = run("container", "run", "-d", "--restart=" + policy,
                                "alpine", "sh", "-c", f"exit {status}", prefix=client)
                row = wait_for(container, client, lambda r: r["State"]["Status"] == "exited")
                check_policy(row, name)
                assert row["RestartCount"] == 0 and row["State"]["ExitCode"] == status, row
                run("rm", container, prefix=client)

            # Attached runs observe the normal process exit, while the supervisor
            # keeps the container available for its bounded retry.
            output = run("run", "--restart=on-failure:1", "--name", "foreground", "alpine",
                         "sh", "-ec", "echo attempt; exit 17", code=17, prefix=client)
            assert "attempt" in output
            row = wait_for("foreground", client, lambda r: r["State"]["Status"] == "exited")
            assert row["RestartCount"] == 1 and row["State"]["ExitCode"] == 17
            assert run("logs", "foreground", prefix=client).splitlines() == ["attempt"] * 2
            run("rm", "foreground", prefix=client)

            # All unbounded policies retry and preserve the slot until explicitly stopped.
            for policy, status in (("always", 0), ("unless-stopped", 0), ("on-failure:0", 9)):
                container = run("run", "-d", "--network", "none", "--restart=" + policy,
                                "alpine", "sh", "-c", f"exit {status}", prefix=client)
                row = wait_for(container, client, lambda r: r["State"]["Restarting"] and r["RestartCount"] >= 3)
                check_policy(row, policy.split(":")[0])
                stop_and_check(container, client)
                run("rm", container, prefix=client)

            assert run("run", "--rm", "--restart=always", "--restart=no", "alpine",
                       "echo", "ok", prefix=client) == "ok"
            run("create", "--rm", "--restart=always", "alpine", code=None, prefix=client)

        assert run("run", "--rm", "alpine", "echo", "--restart=guest") == "--restart=guest"
        assert run("run", "--rm", "--restart=no", "--secret", "id=probe,env=WICK_TEST_SECRET",
                   "alpine", "sh", "-ec", 'test "$(cat /run/secrets/probe)" = fixture-secret && echo ok') == "ok"
        assert not run("ps", "-aq")
        # Shut down a disposable engine while an automatic retry is pending.
        container = run("run", "-d", "--restart=always", "alpine", "false")
        wait_for(container, (wick,), lambda r: r["State"]["Restarting"] and r["RestartCount"] >= 4)
    finally:
        run("engine", "stop")
    print("Verified Docker restart policies, retry counts, overrides, stop and engine shutdown")
