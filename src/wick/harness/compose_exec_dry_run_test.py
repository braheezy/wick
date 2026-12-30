"""Verify Compose exec dry-run against a disposable Engine API socket."""
import http.server
import json
import socketserver
import subprocess
import sys
import tempfile
import threading
from pathlib import Path


SNAPSHOT = "/v1.52/wick/compose/v1"
EXEC_ID = "e" * 64


class Engine(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def reply(self, status, value=None):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.server.requests.append(("GET", self.path))
        self.reply(200, self.server.snapshot)

    def do_POST(self):
        self.server.requests.append(("POST", self.path))
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == f"/v1.52/containers/{'b' * 64}/exec":
            self.server.command = body["Cmd"]
            self.reply(201, {"Id": EXEC_ID})
        elif self.path == f"/v1.52/exec/{EXEC_ID}/start":
            self.reply(200 if body["Detach"] else 400)
        else:
            self.reply(400)


def exercise(wick, root, server):
    containers = []
    for number, state, identity in ((1, "running", "a"), (2, "running", "b"),
                                    (3, "exited", "c")):
        containers.append(dict(id=identity * 64, name=f"demo-app-{number}", state=state,
                               owner=dict(project="demo", service="app", number=number,
                                          hash="d" * 64), digest=None, private=False,
                               published=False, bound=False))
    server.snapshot = dict(capacity=32, containers=containers, images=[], volumes=False,
                           publish=False, export_path=None, writable=False)
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")

    def run(args, status, requests, message=""):
        server.requests = []
        result = subprocess.run([wick, "compose", "-p", "demo", *args], cwd=root,
                                env=env, capture_output=True, text=True, timeout=5)
        assert result.returncode == status and not result.stdout, (args, result)
        if status:
            assert result.stderr and message in result.stderr, (args, result)
        else:
            assert not result.stderr, (args, result)
        assert server.requests == requests, (args, server.requests)

    read = [("GET", SNAPSHOT)]
    for flags in (["--dry-run", "exec"], ["exec", "--dry-run"],
                  ["exec", "--dry-run=true"], ["--dry-run=false", "exec", "--dry-run"]):
        run([*flags, "-d", "--index", "2", "app", "touch", "/marker"], 0, read)
        run([*flags, "-T", "app", "true"], 1, read, "interactive exec in dry-run mode")
        for index in ("3", "4"):
            run([*flags, "-d", "--index", index, "app", "true"], 1, read,
                "service not running")

    writes = read + [("POST", f"/v1.52/containers/{'b' * 64}/exec"),
                     ("POST", f"/v1.52/exec/{EXEC_ID}/start")]
    for flags in (["exec"], ["exec", "--dry-run=false"], ["--dry-run=false", "exec"],
                  ["--dry-run", "exec", "--dry-run=false"],
                  ["exec", "--dry-run", "--dry-run=false"]):
        run([*flags, "-d", "--index", "2", "app", "echo", "--dry-run"], 0, writes)
        assert server.command == ["echo", "--dry-run"]
    for args in (["exec", "--dry-run=invalid", "app", "true"],
                 ["exec", "--dry-run", "app"], ["--dry-run", "run", "--rm", "app"]):
        run(args, 1, [])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        root = Path(directory)
        (root / "compose.yaml").write_text("services: {app: {image: alpine}}\n")
        with socketserver.UnixStreamServer(str(root / "sock"), Engine) as server:
            worker = threading.Thread(target=server.serve_forever)
            worker.start()
            try:
                exercise(Path(sys.argv[1]).resolve(), root, server)
            finally:
                server.shutdown()
                worker.join()
    print("Compose exec dry-run validates replicas without creating or starting an exec")
