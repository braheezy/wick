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
        self.reply(200, dict(containers=[], images=[dict(name="busybox:1.37", digest="sha256:" + "b" * 64)],
                             volumes=False, publish=False, export_path=None, writable=False))

    def do_POST(self):
        self.server.requests.append(("POST", self.path))
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path.startswith("/v1.52/containers/create?"):
            self.server.create = json.loads(body)
            self.reply(201, {"Id": container_id})
        elif self.path == f"/v1.52/containers/{container_id}/start":
            self.reply(500 if self.server.fail_start else 204)
        else:
            self.reply(400)

    def do_DELETE(self):
        self.server.requests.append(("DELETE", self.path))
        self.reply(204)


with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    path = Path(home, "engine.sock")
    Path(home, "compose.yaml").write_text("services: {app: {image: busybox:1.37, network_mode: none}}\n")
    env = dict(HOME=home, PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{path}")
    with socketserver.UnixStreamServer(str(path), Engine) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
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
                create = server.requests[1]
                assert create[0] == "POST" and create[1].startswith("/v1.52/containers/create?name=wire-run-")
                expected = [("GET", "/v1.52/wick/compose/v1?images=busybox:1.37"), create,
                            ("POST", f"/v1.52/containers/{container_id}/start")]
                if failed:
                    expected.append(("DELETE", f"/v1.52/containers/{container_id}?force=1"))
                assert server.requests == expected, server.requests
        finally:
            server.shutdown()
            worker.join()
    print("Verified detached create/start response, auto-remove policy and failed-start cleanup")
