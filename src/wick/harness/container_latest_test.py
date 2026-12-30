"""Compare container list latest/last request semantics with Docker CLI 29.10.2."""
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlsplit


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, body):
        self.send_response(200)
        self.send_header("API-Version", "1.52")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_HEAD(self):
        assert self.path == "/_ping", self.path
        self.reply(b"")

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/_ping":
            self.reply(b"OK")
            return
        assert url.path in ("/containers/json", "/v1.52/containers/json"), self.path
        self.server.requests.append(parse_qs(url.query))
        self.reply(b"[]")


def exercise(wick, home):
    sock = home / "api.sock"
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    cases = (
        (("container", "ls", "--latest"), {"limit": ["1"]}),
        (("container", "list", "-l"), {"limit": ["1"]}),
        (("container", "ps", "--latest=true"), {"limit": ["1"]}),
        (("ps", "-al"), {"all": ["1"], "limit": ["1"]}),
        (("ps", "--latest=false"), {}),
        (("ps", "-l", "--latest=false"), {}),
        (("ps", "--latest=false", "-l"), {"limit": ["1"]}),
        (("ps", "-l", "-n2"), {"limit": ["2"]}),
        (("ps", "-n2", "-l"), {"limit": ["2"]}),
        (("ps", "-l", "-n-1"), {"limit": ["1"]}),
        (("ps", "-l", "-n0"), {}),
        (("ps", "-l", "-n-2"), {}),
        (("ps", "-l", "-f", "status=exited"), {"limit": ["1"], "filters": [
            '{"status":{"exited":true}}']}),
    )
    with socketserver.UnixStreamServer(str(sock), Engine) as server:
        server.requests = []
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            for binary in ("docker", wick):
                for args, expected in cases:
                    server.requests.clear()
                    actual = subprocess.check_output([binary, *args, "-q"], env=env,
                                                     cwd=home, text=True, timeout=10)
                    assert actual == "", (binary, args, actual)
                    assert server.requests == [expected], (binary, args, server.requests, expected)
                for args in (("--latest=bad",), ("--latest", "unexpected")):
                    server.requests.clear()
                    result = subprocess.run([binary, "container", "ls", *args], env=env,
                                            cwd=home, capture_output=True, timeout=10)
                    assert result.returncode and not server.requests, (binary, args, result)
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as root:
        exercise(Path(sys.argv[1]).resolve(), Path(root))
    print("Container list latest flag routing and precedence passed")
