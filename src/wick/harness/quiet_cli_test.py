"""Exercise quiet list, pull, load and create output on a disposable Engine socket."""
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

ID = "a" * 64
DIGEST = "sha256:" + ID


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, status, body=b""):
        self.send_response(status)
        self.send_header("API-Version", "1.52")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_HEAD(self):
        self.reply(200)

    def do_GET(self):
        path = urlsplit(self.path).path.removeprefix("/v1.52")
        if path == "/_ping":
            self.reply(200, b"OK")
            return
        if path == "/wick/compose/v1":
            snapshot = dict(capacity=32, containers=[], volumes=False, publish=False,
                            export_path=None, writable=False,
                            images=[dict(name="busybox", digest=None)])
            self.reply(200, json.dumps(snapshot).encode())
            return
        rows = {
            "/containers/json": [{"Id": ID, "Names": ["/app"], "Image": "busybox"}],
            "/images/json": [{"Id": DIGEST, "RepoTags": ["busybox:latest", "busybox:test"]}],
            "/images/busybox/history": [
                dict(Id=identity, Created=0, CreatedBy="COPY", Tags=[], Size=0, Comment="")
                for identity in (DIGEST, "<missing>")
            ],
            "/networks": [{"Id": ID, "Name": "bridge", "Driver": "bridge", "Scope": "local"}],
            "/volumes": {"Volumes": [{"Name": "data", "Driver": "local"}]},
        }
        self.reply(200, json.dumps(rows[path]).encode())

    def do_POST(self):
        path = urlsplit(self.path).path.removeprefix("/v1.52")
        if path == "/images/load":
            assert "quiet=1" in self.path, self.path
            assert self.headers["Transfer-Encoding"] == "chunked"
            while count := int(self.rfile.readline(), 16):
                assert len(self.rfile.read(count)) == count
                assert self.rfile.read(2) == b"\r\n"
            assert self.rfile.readline() == b"\r\n"
            self.reply(200, b'{"stream":"Loaded image: busybox:latest\\n"}\n')
            return
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if path == "/images/create":
            self.server.pulled = True
            lines = [{"id": "a" * 12, "status": "Already exists"},
                     {"status": f"Digest: {DIGEST}"}]
            self.reply(200, b"".join(json.dumps(line).encode() + b"\n" for line in lines))
        elif path == "/containers/create":
            if not self.server.pulled:
                self.reply(404, b'{"message":"missing image"}')
            else:
                self.reply(201, json.dumps({"Id": ID}).encode())
        elif path == f"/containers/{ID}/start":
            self.reply(204)
        else:
            raise AssertionError(path)


def exercise(wick, home):
    sock = home / "sock"
    (home / "compose.yaml").write_text("services: {app: {image: busybox, network_mode: none}}\n")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    with socketserver.UnixStreamServer(str(sock), Engine) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            def run(*args, data=None):
                result = subprocess.run([wick, *args], env=env, cwd=home, input=data,
                                        capture_output=True, timeout=10)
                assert result.returncode == 0, (args, result)
                return result.stdout, result.stderr

            cases = [
                (("ps", "container ls", "container list", "container ps"), ID[:12]),
                (("images", "image ls", "image list"), ID[:12] + "\n" + ID[:12]),
                (("network ls", "network list"), ID[:12]),
                (("volume ls", "volume list"), "data"),
            ]
            for commands, expected in cases:
                for command in commands:
                    path = command.split()
                    for flag in ("--quiet", "-q", "--quiet=true"):
                        assert run(*path, flag) == ((expected + "\n").encode(), b"")
                    assert run(*path, "-q", "--quiet=false") == run(*path)
                    if command.startswith("network"):
                        assert run(*path, "-q", "--no-trunc") == (ID.encode() + b"\n", b"")
                    pattern = "{{.Driver}}" if command.startswith("volume") else "{{.ID}}"
                    args = [*path, "-q", "--format", pattern]
                    reference = subprocess.run(["docker", *args], env=env, cwd=home,
                                               capture_output=True, timeout=10)
                    assert reference.returncode == 0, reference
                    assert run(*args) == (reference.stdout, reference.stderr)

            for command in ("history", "image history"):
                for flag in ("-q", "--quiet", "--quiet=true"):
                    for extra in ((), ("--no-trunc",), ("--format", "{{.ID}}")):
                        args = [*command.split(), flag, *extra, "busybox"]
                        expected = subprocess.check_output(["docker", *args], env=env,
                                                           cwd=home, timeout=10)
                        assert run(*args) == (expected, b"")
                assert run(*command.split(), "-q", "--quiet=false", "busybox") == run(
                    *command.split(), "busybox")
            for command in ("pull", "image pull"):
                for flag in ("--quiet", "-q"):
                    expected = subprocess.check_output(
                        ["docker", *command.split(), flag, "busybox:latest"],
                        env=env, cwd=home, timeout=10)
                    assert run(*command.split(), flag, "busybox:latest") == (expected, b"")
            for command in ("load", "image load"):
                for flag in ("--quiet", "-q", "--quiet=true", "--quiet=false"):
                    assert run(*command.split(), flag, data=b"archive") == (
                        b"Loaded image: busybox:latest\n", b"")
            for command in ("create", "container create", "run -d", "container run -d"):
                for flag in ("--quiet", "-q", "--quiet=true"):
                    server.pulled = False
                    assert run(*command.split(), flag, "busybox") == (ID.encode() + b"\n", b"")
                server.pulled = False
                stdout, stderr = run(*command.split(), "-q", "--quiet=false", "busybox")
                assert stdout == ID.encode() + b"\n"
                assert b"Unable to find image 'busybox:latest' locally\n" in stderr
                assert b"Already exists" in stderr
                stdout, stderr = run(*command.split(), "--pull=always", "-q", "busybox")
                assert (stdout, stderr) == (ID.encode() + b"\n", b"")
                stdout, stderr = run(*command.split(), "--pull=always", "busybox")
                assert stdout == ID.encode() + b"\n" and b"Already exists" in stderr

            for flag in ("--quiet", "-q", "--quiet=true"):
                assert run("compose", "pull", flag) == (b"", b"")
            assert run("compose", "pull", "-q", "--quiet=false") == (
                b"Pulled busybox\n", b"")
            for flags in (("--quiet-build", "--quiet-pull"), ("--quiet-pull=true",)):
                server.pulled = False
                stdout, stderr = run("compose", "--progress=plain", "up", "-d", *flags)
                assert server.pulled and stdout == b"create app\nstart app\n" and not stderr
            server.pulled = False
            stdout, stderr = run("compose", "--progress=plain", "up", "-d",
                                 "--quiet-pull", "--quiet-pull=false")
            assert stdout == b"pull app\ncreate app\nstart app\n" and not stderr
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("Quiet Docker command aliases and explicit false passed")
