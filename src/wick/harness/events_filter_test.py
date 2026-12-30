"""Check Docker events filter serialization on a disposable Engine API socket."""
import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit

wick = Path(sys.argv[1]).resolve()
event = {"Type": "container", "Action": "start", "Actor": {"ID": "a" * 64}}


class Engine(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_GET(self):
        self.server.requests.append(self.path)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write((json.dumps(event) + "\n").encode())


with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    path = Path(home, "engine.sock")
    env = dict(HOME=home, PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{path}")
    with socketserver.UnixStreamServer(str(path), Engine) as server:
        server.requests = []
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            for command in (["events"], ["system", "events"]):
                for options, expected in (
                    ([], {}),
                    (["-fevent=start", "--filter=event=die", "-f", "event=start",
                      "--filter", "type=container", "-f", "label=tier=a+b & c=d"],
                     {"event": {"start": True, "die": True}, "type": {"container": True},
                      "label": {"tier=a+b & c=d": True}}),
                ):
                    result = subprocess.run([wick, *command, *options], env=env,
                                            text=True, capture_output=True, timeout=10)
                    assert result.returncode == 0, result
                    assert json.loads(result.stdout) == event, result
                    request = urlsplit(server.requests.pop())
                    assert request.path == "/v1.52/events", request
                    query = parse_qs(request.query)
                    if expected:
                        assert set(query) == {"filters"}, query
                        assert json.loads(query["filters"][0]) == expected, query
                    else:
                        assert query == {}, query
                for invalid in (["--filter", "event"], ["-f", "=start"], ["-f"], ["app"]):
                    result = subprocess.run([wick, *command, *invalid], env=env,
                                            text=True, capture_output=True, timeout=10)
                    assert result.returncode != 0, result
                assert not server.requests, server.requests
        finally:
            server.shutdown()
            worker.join()
print("Verified events aliases, repeatable filters, encoding and malformed arguments")
