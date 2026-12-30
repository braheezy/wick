"""Docker CLI 29.10.2 stats selection against a disposable managed Wick engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])

    def run(*args):
        return subprocess.check_output(args, cwd=home, env=env, timeout=90, text=True).strip()

    try:
        run(wick, "engine", "start")
        socket = run(wick, "engine", "socket")
        assert socket.startswith("unix://" + home + "/")

        def stats(prefix, field, *args):
            output = run(*prefix, "container", "stats", "--no-stream",
                         "--format", "{{." + field + "}}", *args)
            return set(output.splitlines())

        clients = ((wick,), ("docker", "--host", socket))
        fields = ("name", "Name")
        for prefix, field in zip(clients, fields):
            assert stats(prefix, field, "--all") == set()

        active_id = run(wick, "run", "-d", "--name", "active",
                        "busybox:1.37", "sleep", "120")
        run(wick, "run", "--name", "finished", "busybox:1.37", "true")
        run(wick, "create", "--name", "pending", "busybox:1.37", "true")

        for prefix, field in zip(clients, fields):
            assert stats(prefix, field) == {"active"}
            for flag in ("--all", "-a", "--all=true"):
                assert stats(prefix, field, flag) == {"active", "finished", "pending"}
            assert stats(prefix, field, "--all", "--all=false") == {"active"}
            assert stats(prefix, field, "--all=false", "-a") == {"active", "finished", "pending"}
            assert stats(prefix, field, "--all", "pending") == {"pending"}
            assert stats(prefix, field, "active", "finished") == {"active", "finished"}
            assert stats(prefix, "ID", "active") == {active_id[:12]}
            assert stats(prefix, "ID", "--no-trunc", "active") == {active_id}
            assert stats(prefix, "ID", "--no-trunc", "--no-trunc=false", "active") == {
                active_id[:12]
            }

        rows = [json.loads(row) for row in run(
            wick, "stats", "--no-stream", "--all", "--format", "{{json .}}"
        ).splitlines()]
        by_name = {row["name"]: row for row in rows}
        assert by_name["active"]["pids_stats"]["current"] > 0
        for name in ("finished", "pending"):
            row = by_name[name]
            assert row["memory_stats"]["usage"] == row["pids_stats"]["current"] == 0
            assert row["cpu_stats"]["cpu_usage"]["total_usage"] == 0

        run(wick, "start", "pending")
        run(wick, "wait", "pending")
        run(wick, "rm", "-f", "active", "finished", "pending")
        for prefix, field in zip(clients, fields):
            assert stats(prefix, field, "--all") == set()
    finally:
        run(wick, "engine", "stop")

print("Verified stats selection, stopped counters and lifecycle cleanup")
