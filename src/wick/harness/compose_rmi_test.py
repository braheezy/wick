"""Compose down image removal over a disposable Engine API socket."""
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler


ID = "a" * 64
CONTAINER = dict(id=ID, name="trial-built-1", state="running", digest=None,
                 owner=dict(project="trial", service="built", hash="b" * 64),
                 private=False, published=False, bound=False)


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def respond(self, status, value=None):
        data = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.path = self.path.removeprefix("/v1.52")
        if self.path == "/wick/compose/v1":
            self.respond(200, dict(containers=self.server.containers, images=[],
                                   volumes=True, publish=False, export_path=None, writable=False))
        elif self.path == f"/containers/{ID}/json":
            self.respond(200, dict(Id=ID, Mounts=[]))
        else:
            self.respond(404)

    def do_POST(self):
        self.path = self.path.removeprefix("/v1.52")
        self.server.mutations.append((self.command, self.path))
        self.respond(204 if self.path.startswith(f"/containers/{ID}/stop?") else 400)

    def do_DELETE(self):
        self.path = self.path.removeprefix("/v1.52")
        self.server.mutations.append((self.command, self.path))
        if self.path == f"/containers/{ID}":
            if self.server.fail_remove:
                self.respond(500)
                return
            self.server.containers = []
            self.respond(204)
        elif self.path == "/volumes/trial_data":
            self.respond(204)
        elif self.path.startswith("/images/"):
            self.respond(self.server.image_status.get(self.path, 404), [])
        else:
            self.respond(400)


def exercise(binary, root):
    sock = root / "api.sock"
    env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    (root / "compose.yaml").write_text("""services:
  built: {build: missing, volumes: ['data:/data']}
  named: {image: 'demo/remote:dev'}
  alias: {image: 'docker.io/demo/remote:dev'}
  pinned: {image: busybox}
  hidden: {image: alpine, profiles: [debug]}
volumes: {data: {}}
""")
    with socketserver.UnixStreamServer(str(sock), Engine) as server:
        server.containers = [CONTAINER]
        server.mutations = []
        server.fail_remove = False
        server.image_status = {"/images/trial-built:latest": 200,
                               "/images/demo/remote:dev": 404,
                               "/images/busybox:latest": 409}
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            def run(*args, fail=False):
                result = subprocess.run([binary, "compose", "-p", "trial", "down", *args],
                                        cwd=root, env=env, capture_output=True, text=True, timeout=20)
                assert (result.returncode != 0) == fail, result
                return result.stdout

            run("--rmi=invalid", fail=True)
            run("--rmi", fail=True)
            assert not server.mutations
            preview = run("--dry-run", "--rmi=local", "-v")
            assert "remove built" in preview and "remove volume trial_data" in preview, preview
            assert "remove image trial-built:latest" in preview, preview
            assert "remote" not in preview and not server.mutations, preview

            server.fail_remove = True
            run("--rmi=all", fail=True)
            assert server.mutations == [("POST", f"/containers/{ID}/stop?t=10"),
                                        ("DELETE", f"/containers/{ID}")], server.mutations
            server.fail_remove = False
            server.mutations.clear()
            run("--rmi", "local", "-v")
            assert server.mutations == [("POST", f"/containers/{ID}/stop?t=10"),
                                        ("DELETE", f"/containers/{ID}"),
                                        ("DELETE", "/volumes/trial_data"),
                                        ("DELETE", "/images/trial-built:latest")], server.mutations

            # Repeated teardown still works with no remaining containers.
            server.image_status["/images/trial-built:latest"] = 404
            server.mutations.clear()
            result = run("--rmi=all")
            assert server.mutations == [("DELETE", f"/images/{name}") for name in
                                        ("trial-built:latest", "demo/remote:dev", "busybox:latest")]
            assert "keep image busybox:latest (in use)" in result, result
            server.mutations.clear()
            server.image_status["/images/demo/remote:dev"] = 500
            run("--rmi=all", fail=True)
            assert server.mutations == [("DELETE", f"/images/{name}") for name in
                                        ("trial-built:latest", "demo/remote:dev", "busybox:latest")]
            server.mutations.clear()
            run("hidden", "--rmi=all")
            assert server.mutations == [("DELETE", "/images/alpine:latest")]
            server.mutations.clear()
            run()
            assert not server.mutations
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp))
    print("Compose down --rmi modes, teardown ordering, selection, dry run and retry passed")
