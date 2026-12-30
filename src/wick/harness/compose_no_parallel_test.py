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
            for flags, peak in (
                ((), 2),
                (("--no-parallel",), 1),
                (("--no-parallel=true",), 1),
                (("--no-parallel", "--no-parallel=false"), 2),
                (("--no-parallel=false", "--no-parallel"), 1),
            ):
                server.seen = []
                server.active = server.peak = 0
                result = subprocess.run([binary, "compose", "--parallel=4", "pull", *flags],
                                        cwd=home, env=env, timeout=15, capture_output=True, text=True)
                assert result.returncode == 0, result.stderr
                assert sorted(server.seen) == sorted(IMAGES), server.seen
                assert server.peak == peak, (flags, server.peak)
            result = subprocess.run([binary, "compose", "pull", "--no-parallel=invalid"],
                                    cwd=home, env=env, timeout=10, capture_output=True)
            assert result.returncode != 0, result
            assert not (home / ".wick").exists()
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("Compose pull --no-parallel scheduling passed")
