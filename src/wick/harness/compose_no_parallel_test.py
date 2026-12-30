"""Check native Compose pull scheduling against a disposable local API socket."""
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlsplit


IMAGES = ["alpine:3.22", "busybox:1.37"]
WARNING = "option '--parallel' is DEPRECATED and will be ignored."


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, data):
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlsplit(self.path)
        assert url.path == "/v1.52/wick/compose/v1", self.path
        images = parse_qs(url.query)["images"][0].split(",")
        assert sorted(images) == sorted(IMAGES), images
        self.reply(json.dumps(dict(containers=[], volumes=False, publish=False,
                                   export_path=None, writable=False,
                                   images=[dict(name=name, digest=None) for name in images])).encode())

    def do_POST(self):
        url = urlsplit(self.path)
        assert url.path == "/v1.52/images/create", self.path
        query = parse_qs(url.query)
        image = query["fromImage"][0] + ":" + query["tag"][0]
        state = self.server
        with state.condition:
            state.seen.append(image)
            state.active += 1
            state.peak = max(state.peak, state.active)
            state.condition.notify_all()
            # Hold the first response briefly to expose concurrent admission.
            if len(state.seen) == 1:
                state.condition.wait_for(lambda: len(state.seen) == 2, timeout=1)
            state.active -= 1
        self.reply(b'{"status":"Digest: sha256:' + b"a" * 64 + b'"}\n')


class Server(socketserver.ThreadingUnixStreamServer):
    condition = threading.Condition()


def exercise(binary, home):
    sock = home / "api.sock"
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    (home / "compose.yaml").write_text("services:\n" + "".join(
        f"  service{i}: {{image: {image}}}\n" for i, image in enumerate(IMAGES)))
    with Server(str(sock), Engine) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            for limit, flags, peak, warnings in (
                (4, (), 2, 0),
                (4, ("--no-parallel",), 1, 0),
                (4, ("--no-parallel=true",), 1, 0),
                (4, ("--no-parallel", "--no-parallel=false"), 2, 0),
                (4, ("--no-parallel=false", "--no-parallel"), 1, 0),
                (4, ("--parallel",), 2, 1),
                (4, ("--parallel=true",), 2, 1),
                (4, ("--parallel=false",), 2, 1),
                (4, ("--parallel=false", "--parallel"), 2, 1),
                (1, ("--parallel",), 1, 1),
                (4, ("service0", "--parallel", "service1"), 1, 1),
                (4, ("--no-parallel", "--parallel"), 1, 1),
                (4, ("--parallel", "--no-parallel"), 1, 1),
            ):
                server.seen = []
                server.active = server.peak = 0
                result = subprocess.run([binary, "compose", f"--parallel={limit}", "pull", *flags],
                                        cwd=home, env=env, timeout=15, capture_output=True, text=True)
                assert result.returncode == 0, result.stderr
                assert sorted(server.seen) == sorted(IMAGES), server.seen
                assert server.peak == peak, (limit, flags, server.peak)
                assert result.stderr.count(WARNING) == warnings, result.stderr
                assert WARNING not in result.stdout, result.stdout
            server.seen = []
            for flag in ("--no-parallel=invalid", "--parallel=invalid"):
                result = subprocess.run([binary, "compose", "pull", flag],
                                        cwd=home, env=env, timeout=10, capture_output=True, text=True)
                assert result.returncode != 0, result
                assert WARNING not in result.stderr, result.stderr
            result = subprocess.run([binary, "compose", "pull", "--parallel=false", "--dry-run"],
                                    cwd=home, env=env, timeout=10, capture_output=True, text=True)
            assert result.returncode == 0, result.stderr
            assert result.stderr.count(WARNING) == 1, result.stderr
            assert sorted(result.stdout.splitlines()) == sorted(f"Would pull {image}" for image in IMAGES)
            assert not server.seen, server.seen
            assert not (home / ".wick").exists()
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("Compose pull parallel flag scheduling passed")
