"""Check Compose log cutoff requests and replica selection without a VM."""
import json
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qs, urlsplit

from progress_test import log_frame, respond


def exercise(wick, root, listener):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    command = [wick, "compose", "-p", "demo", "logs"]
    containers = [
        dict(id=identity * 64, name=f"demo-app-{number}", state="running",
             owner=dict(project="demo", service="app", number=number, hash="c" * 64),
             digest=None, private=False, published=False, bound=False)
        for number, identity in enumerate("ab", 1)
    ]
    snapshot = json.dumps(dict(capacity=32, containers=containers, images=[],
                               volumes=False, publish=False, export_path=None,
                               writable=False)).encode()

    def run(flags, expected_records):
        requests = []
        with subprocess.Popen([*command, *flags], cwd=root, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                with respond(listener, b"/wick/compose/v1") as conn:
                    conn.sendall(snapshot)
                for record in expected_records:
                    route = f"/containers/{record['id']}/logs?".encode()
                    with respond(listener, route, requests) as conn:
                        conn.sendall(log_frame(1, b"before\n"))
                stdout, stderr = child.communicate(timeout=5)
                assert child.returncode == 0 and not stderr, (flags, stdout, stderr)
                assert stdout == b"before\n" * len(expected_records), stdout
            finally:
                if child.poll() is None:
                    child.kill()
        return [parse_qs(urlsplit(request.decode()).query) for request in requests]

    base = ["--no-log-prefix", "app"]
    query, = run([*base, "--index=2", "--until", "1970-01-01T00:00:13.123456789Z",
                  "--since=12.25", "--tail=3", "-ft"], containers[1:])
    assert query == dict(stdout=["1"], stderr=["1"], follow=["true"],
                         timestamps=["true"], tail=["3"], since=["12.250000000"],
                         until=["13.123456789"]), query

    env["TZ"] = "EST5"
    query, = run([*base, "--index=1", "--since=1970-01-01", "--until=1970-01-01T10:30:01.01+05:30"], containers[:1])
    assert query["since"] == ["18000.000000000"] and query["until"] == ["18001.010000000"], query
    query, = run([*base, "--index=1", "--until=1970-01-01T00:00:13-01:00"], containers[:1])
    assert query["until"] == ["3613.000000000"], query

    query, = run([*base, "--index=1", "-ft", "--follow=false", "--timestamps=false"], containers[:1])
    assert query.get("follow", ["false"]) == query.get("timestamps", ["false"]) == ["false"], query

    start = time.time_ns()
    queries = run([*base, "--until=1h"], containers)
    finish = time.time_ns()
    assert queries[0] == queries[1], queries
    seconds, fraction = queries[0]["until"][0].split(".")
    cutoff = int(seconds) * 10**9 + int(fraction)
    assert start - 3600 * 10**9 <= cutoff <= finish - 3600 * 10**9, queries

    query, = run([*base, "--index=1", "--until=0"], containers[:1])
    assert query["until"] == ["0.000000000"], query
    query, = run([*base, "--index=1"], containers[:1])
    assert "until" not in query, query

    for flags in (["--until"], ["--until="], ["--until=1&follow=true"],
                  ["--until=2025-02-29T00:00:00Z"], ["--until=9999999999999h"]):
        result = subprocess.run([*command, *flags], cwd=root, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode and not result.stdout, result
        assert not select.select([listener], [], [], 0)[0], flags


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        root = Path(directory)
        (root / "compose.yaml").write_text("services: {app: {image: busybox}}\n")
        listener.bind(str(root / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), root, listener)
    print("Compose logs --until forwards shared cutoffs and rejects invalid times")
