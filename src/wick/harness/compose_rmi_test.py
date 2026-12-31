"""Compose down image removal over a disposable Engine API socket."""
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit
from http.server import BaseHTTPRequestHandler


ID = "a" * 64
ANONYMOUS = "anon" + "c" * 20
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
                                   volumes=True, publish=False, export_path=None, writable=False,
                                   project_images=self.server.scoped))
        elif self.path == "/volumes":
            self.respond(200, dict(Volumes=[dict(Name=name, Labels=labels)
                                            for name, labels in self.server.listed.items()]))
        elif self.path.startswith("/volumes/"):
            name = self.path.split("/")[-1]
            self.server.inspected.append(name)
            if self.server.volume_status != 200:
                self.respond(self.server.volume_status)
            else:
                self.respond(200, dict(Name=name, Labels=self.server.labels.get(name)))
        elif self.path.startswith("/images/json?"):
            query = parse_qs(urlsplit(self.path).query)
            assert json.loads(query["filters"][0]) == {"label": {"com.docker.compose.project=trial": True}}
            def image(service, *tags, project="trial"):
                labels = {"com.docker.compose.project": project, "com.docker.compose.service": service}
                return dict(Id="sha256:" + ID, Labels=labels, RepoTags=tags)
            self.respond(200, [image("named", "demo/remote:dev", "keep:other"),
                               image("built", "trial-built:latest"), image("pinned"),
                               image("hidden", "profile:disabled"), image("gone", "old:dev"),
                               image("named", "foreign:dev", project="another")])
        elif self.path == f"/containers/{ID}/json":
            self.respond(200, dict(Id=ID, Mounts=[dict(Type="volume", Name=ANONYMOUS, Destination="/cache"),
                                                       dict(Type="volume", Name="trial_data", Destination="/data")]))
        else:
            self.respond(404)

    def do_POST(self):
        self.path = self.path.removeprefix("/v1.52")
        self.server.mutations.append((self.command, self.path))
        if self.path == "/wick/images/prune":
            self.server.scope = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.respond(200, dict(ImagesDeleted=[], SpaceReclaimed=0))
            return
        self.respond(204 if self.path.startswith(f"/containers/{ID}/stop?") else 400)

    def do_DELETE(self):
        self.path = self.path.removeprefix("/v1.52")
        self.server.mutations.append((self.command, self.path))
        if self.path in (f"/containers/{ID}", f"/containers/{ID}?v=1"):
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
        server.listed = {}
        server.inspected = []
        server.labels = {"trial_data": {"com.docker.compose.project": "trial"}}
        server.volume_status = 200
        server.scoped = False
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
            assert ANONYMOUS not in preview
            server.labels[ANONYMOUS] = {"com.docker.volume.anonymous": ""}
            assert "remove volume " + ANONYMOUS in run("--dry-run", "-v")
            assert not server.mutations

            server.fail_remove = True
            run("--rmi=all", fail=True)
            assert server.mutations == [("POST", f"/containers/{ID}/stop?t=10"),
                                        ("DELETE", f"/containers/{ID}")], server.mutations
            server.fail_remove = False
            server.mutations.clear()
            run("--rmi", "local", "-v")
            assert server.mutations == [("POST", f"/containers/{ID}/stop?t=10"),
                                        ("DELETE", f"/containers/{ID}?v=1"),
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

            server.scoped = True
            server.image_status["/images/demo/remote:dev"] = 200
            preview = run("--dry-run", "--rmi=local")
            assert "remove image demo/remote:dev" in preview and not server.mutations, preview
            guard = "?wick-id=sha256:" + ID
            server.image_status["/images/demo/remote:dev" + guard] = 412
            assert "tag changed" in run("named", "--rmi=local")
            assert server.mutations == [("DELETE", "/images/demo/remote:dev" + guard),
                                        ("POST", "/wick/images/prune")], server.mutations
            assert server.scope["selected"] == ["named"] and server.scope["declared"] is None
            server.mutations.clear()
            run("--remove-orphans", "--rmi=local")
            assert server.mutations == [("DELETE", "/images/trial-built:latest"),
                                        ("DELETE", "/images/demo/remote:dev" + guard),
                                        ("DELETE", "/images/old:dev" + guard),
                                        ("POST", "/wick/images/prune")], server.mutations
            assert server.scope["project"] == "trial"
            assert "hidden" in server.scope["declared"] and "hidden" not in server.scope["selected"]

            # A missing, unlabelled or foreign volume is never ours to remove.
            server.mutations.clear()
            for labels in (None, {}, {"com.docker.compose.project": "different"}):
                server.labels["trial_data"] = labels
                assert "remove volume" not in run("--dry-run", "-v")
                run("-v")
                assert not server.mutations
            server.volume_status = 404
            run("-v")
            server.volume_status = 500
            run("-v", fail=True)
            assert not server.mutations

            # Dependency closure applies to volumes and images. Protect an
            # alias referenced only by a disabled service without live pins.
            server.volume_status = 200
            server.labels["trial_data"] = {"com.docker.compose.project": "trial"}
            server.inspected.clear()
            (root / "compose.yaml").write_text("""services:
  db: {image: postgres, volumes: [shared:/shared]}
  api: {image: app, depends_on: [db]}
  worker: {image: jobs, depends_on: [api], volumes: [data:/data]}
  offline:
    image: debug
    profiles: [debug]
    volumes: [{type: volume, source: other, target: /backup}]
volumes:
  data: {}
  shared: {name: archive}
  other: {name: archive}
""")
            run("--volumes", "--rmi=local", "db")
            assert server.inspected == ["trial_data"], server.inspected
            assert server.mutations == [("DELETE", "/volumes/trial_data"), ("POST", "/wick/images/prune")], server.mutations
            assert set(server.scope["selected"]) == {"db", "api", "worker"}, server.scope

            # Fileless teardown uses saved image names and volume labels.
            # A targeted retry must never widen into a project-wide sweep.
            run("absent", "-v", fail=True)
            (root / "compose.yaml").unlink()
            server.scoped = False
            server.mutations.clear()
            server.inspected.clear()
            server.containers = [dict(CONTAINER, state="exited", image="busybox")]
            server.listed = {
                "trial_data": {"com.docker.compose.project": "trial", "com.docker.compose.volume": "data"},
                "unused": {"com.docker.compose.project": "trial", "com.docker.compose.volume": "unused"},
                "foreign": {"com.docker.compose.project": "other", "com.docker.compose.volume": "other"},
                "unlabelled": None,
            }
            server.labels.update(server.listed)
            run("--volume", "--rmi=all", "built", "missing")
            assert server.inspected == ["trial_data"], server.inspected
            assert server.mutations == [("DELETE", f"/containers/{ID}?v=1"),
                                        ("DELETE", "/volumes/trial_data"),
                                        ("DELETE", "/images/busybox:latest")], server.mutations
            server.inspected.clear()
            server.mutations.clear()
            run("--volumes", "--remove-orphans", "built")
            assert not server.inspected and not server.mutations
            server.labels["unused"] = {"com.docker.compose.project": "other"}
            run("-v")
            assert server.inspected == ["trial_data", "unused"], server.inspected
            assert server.mutations == [("DELETE", "/volumes/trial_data")], server.mutations
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp))
    print("Compose down --rmi modes, teardown ordering, selection, dry run and retry passed")
