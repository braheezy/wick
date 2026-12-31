"""Exercise the detached CLI against a disposable Engine API socket without a VM."""
import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading

wick = Path(sys.argv[1]).resolve()
container_id = "a" * 64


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
        self.reply(200, dict(capacity=32, containers=self.server.containers, images=[dict(name="busybox:1.37", digest="sha256:" + "b" * 64)],
                             volumes=False, publish=False, export_path=None, writable=False))

    def do_POST(self):
        self.server.requests.append(("POST", self.path))
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path.startswith("/v1.52/containers/create?"):
            self.server.create = json.loads(body)
            self.reply(201, {"Id": container_id})
        elif self.path == f"/v1.52/containers/{container_id}/start":
            self.reply(500 if self.server.fail_start else 204)
        elif self.path.startswith("/v1.52/containers/") and "/stop?t=" in self.path:
            self.reply(self.server.stop_status)
        else:
            self.reply(400)

    def do_DELETE(self):
        self.server.requests.append(("DELETE", self.path))
        self.reply(self.server.delete_status)


with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    path = Path(home, "engine.sock")
    Path(home, "compose.yaml").write_text("services: {app: {image: busybox:1.37, network_mode: none}}\n")
    env = dict(HOME=home, PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{path}")
    with socketserver.UnixStreamServer(str(path), Engine) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            server.containers = []
            server.stop_status = 204
            server.delete_status = 204
            for options, remove, failed in ((["--detach"], False, False),
                                            (["-d", "--rm"], True, False),
                                            (["--dry-run=false", "-d"], False, False),
                                            (["-d"], False, True)):
                server.requests = []
                server.create = None
                server.fail_start = failed
                result = subprocess.run([wick, "compose", "-p", "wire", "run", *options,
                                         "app", "echo", "--detach"], cwd=home, env=env,
                                        text=True, capture_output=True, timeout=10)
                assert bool(result.returncode) == failed, result
                assert result.stdout == ("" if failed else container_id + "\n"), result
                assert server.create["HostConfig"].get("AutoRemove", False) == remove
                assert server.create["Cmd"] == ["echo", "--detach"]
                assert server.create["WickCompose"]["service"].startswith("run-")
                assert server.create["WickCompose"]["one_off_service"] == "app"
                create = server.requests[1]
                assert create[0] == "POST" and create[1].startswith("/v1.52/containers/create?name=wire-run-")
                expected = [("GET", "/v1.52/wick/compose/v1?images=busybox:1.37"), create,
                            ("POST", f"/v1.52/containers/{container_id}/start")]
                if failed:
                    expected.append(("DELETE", f"/v1.52/containers/{container_id}?force=1"))
                assert server.requests == expected, server.requests
            server.fail_start = False

            def record(service, identity, state="running", project="wire", one_off=None):
                owner = dict(project=project, service=service, number=1, hash="b" * 64)
                if one_off:
                    owner["one_off_service"] = one_off
                return dict(id=identity * 64, name=f"{project}-{service}-1", state=state,
                            owner=owner, digest="sha256:" + "b" * 64, private=False,
                            published=False, bound=False)

            server.containers = [
                record("old", "c"), record("done", "d", "exited"),
                record("old", "e", project="other"),
                record("run-live", "f", one_off="app"),
                record("run-done", "1", "exited", one_off="app"),
            ]
            route = "/v1.52/containers/"
            cleanup = [("POST", route + "c" * 64 + "/stop?t=10"),
                       ("DELETE", route + "c" * 64), ("DELETE", route + "d" * 64),
                       ("DELETE", route + "1" * 64)]
            for args in (["run", "-d", "--no-deps", "--remove-orphans", "app"],
                         ["up", "-d", "--remove-orphans", "app"],
                         ["down", "--remove-orphans", "app"],
                         ["run", "-d", "--no-deps", "--remove-orphans=false", "app"],
                         ["up", "-d", "--remove-orphans=false", "app"],
                         ["down", "--remove-orphans=false", "app"]):
                server.requests = []
                result = subprocess.run([wick, "compose", "-p", "wire", *args],
                                        cwd=home, env=env, capture_output=True, timeout=10)
                assert result.returncode == 0, (args, result)
                calls = server.requests[1:]
                enabled = "--remove-orphans" in args
                if args[0] == "down":
                    expected = cleanup[:-1] + [
                        ("POST", route + "f" * 64 + "/stop?t=10"),
                        ("DELETE", route + "f" * 64), cleanup[-1]]
                    assert calls == (expected if enabled else []), calls
                else:
                    expected = cleanup if enabled else []
                    assert calls[:len(expected)] == expected, calls
                    create, start = calls[len(expected):]
                    assert create[0] == "POST" and create[1].startswith(route + "create?name=")
                    assert start == ("POST", route + container_id + "/start"), calls
            server.stop_status = 304
            server.delete_status = 404
            server.requests = []
            result = subprocess.run([wick, "compose", "-p", "wire", "run", "-d",
                                     "--remove-orphans", "app"], cwd=home, env=env,
                                    capture_output=True, timeout=10)
            assert result.returncode == 0 and server.requests[1:5] == cleanup, result
            server.stop_status = 409
            server.requests = []
            result = subprocess.run([wick, "compose", "-p", "wire", "run", "-d",
                                     "--remove-orphans", "app"], cwd=home, env=env,
                                    capture_output=True, timeout=10)
            assert result.returncode != 0 and server.requests[1:] == cleanup[:1], result
        finally:
            server.shutdown()
            worker.join()
    print("Verified detached startup, failed-start cleanup and orphan mutations for up, run and down")
