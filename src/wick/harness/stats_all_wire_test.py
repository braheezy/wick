"""Exercise native stats selection without a guest, using a disposable socket."""
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler
from urllib.parse import urlsplit

CONTAINERS = [
    dict(Id="a" * 64, Names=["/active"], State="running"),
    dict(Id="b" * 64, Names=["/finished"], State="exited"),
    dict(Id="c" * 64, Names=["/pending"], State="created"),
]


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_HEAD(self):
        assert self.path == "/_ping"
        self.send_response(200)
        self.send_header("API-Version", "1.52")
        self.send_header("OSType", "linux")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        route = urlsplit(self.path)
        path = route.path.removeprefix("/v1.52")
        self.server.requests.append((path, route.query))
        if path == "/containers/json":
            assert route.query in ("", "all=1"), route
            rows = self.server.containers
            value = rows if route.query else [row for row in rows if row["State"] == "running"]
        else:
            _, kind, name, action = path.split("/")
            assert (kind, action, route.query) == ("containers", "stats", "stream=false")
            row = next(row for row in self.server.containers
                       if name in (row["Id"], row["Names"][0][1:]))
            value = dict(id=row["Id"], name=row["Names"][0][1:],
                         pids_stats=dict(current=1))
        body = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


def exercise(wick, root):
    socket = root / "api.sock"
    env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{socket}")
    with socketserver.UnixStreamServer(str(socket), Engine) as server:
        server.containers = CONTAINERS
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            def run(command, flags, expected, requests):
                server.requests = []
                output = subprocess.check_output(
                    [wick, *command, "--no-stream", "--format", "{{.name}}", *flags],
                    env=env, text=True, timeout=10,
                )
                assert output.splitlines() == expected, output
                assert server.requests == requests, server.requests

            active = ["active"]
            all_names = ["active", "finished", "pending"]
            samples = [(f"/containers/{row['Id']}/stats", "stream=false") for row in CONTAINERS]
            running = [("/containers/json", ""), samples[0]]
            all_rows = [("/containers/json", "all=1"), *samples]
            for command in (("container", "stats"), ("stats",)):
                run(command, [], active, running)
                for flag in ("--all", "-a", "--all=true"):
                    run(command, [flag], all_names, all_rows)
                run(command, ["--all", "--all=false"], active, running)
                run(command, ["--all=false", "-a"], all_names, all_rows)
                run(command, ["--all", "pending"], ["pending"],
                    [("/containers/pending/stats", "stream=false")])
                run(command, ["active", "finished"], ["active", "finished"],
                    [("/containers/active/stats", "stream=false"),
                     ("/containers/finished/stats", "stream=false")])
                full_id = CONTAINERS[0]["Id"]
                for flags, expected in (
                    ([], full_id[:12]),
                    (["--no-trunc"], full_id),
                    (["--no-trunc=true"], full_id),
                    (["--no-trunc=false"], full_id[:12]),
                    (["--no-trunc", "--no-trunc=false"], full_id[:12]),
                    (["--no-trunc=false", "--no-trunc"], full_id),
                ):
                    for binary in (wick, "docker"):
                        server.requests = []
                        output = subprocess.check_output(
                            [binary, *command, "--no-stream", "active", *flags,
                             "--format", "{{.ID}}|{{.Container}}|{{.Name}}"],
                            env=env, text=True, timeout=10,
                        )
                        assert output.strip() == f"{expected}|active|active", output
                        assert server.requests == [("/containers/active/stats", "stream=false")]
                    server.requests = []
                    output = subprocess.check_output(
                        [wick, *command, "--no-stream", "--format=json", *flags],
                        env=env, text=True, timeout=10,
                    )
                    sample = json.loads(output)
                    assert sample["ID"] == expected and sample["id"] == full_id, sample
                    assert sample["pids_stats"]["current"] == 1, sample
                    assert sample["Container"] == full_id, sample
                    assert server.requests == running, server.requests
            server.containers = []
            run(("container", "stats"), ["--all"], [], [("/containers/json", "all=1")])
        finally:
            server.shutdown()
            worker.join()


with tempfile.TemporaryDirectory(dir="/private/tmp") as root:
    exercise(Path(sys.argv[1]).resolve(), Path(root))
print("Verified stats selection, ID truncation and Docker parity on a disposable socket")
