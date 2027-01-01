"""Check Docker events filter serialization on a disposable Engine API socket."""
import http.server
import json
import os
from pathlib import Path
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit

wick = Path(sys.argv[1]).resolve()
event = {"Type": "container", "Action": "start",
         "Actor": {"ID": "a" * 64, "Attributes": {"name": "app", "image": "alpine"}},
         "time": 1700000000, "timeNano": 1700000000123000000, "scope": "local"}


class Engine(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("API-Version", "1.52")
        self.send_header("Connection", "close")
        self.end_headers()

    def do_GET(self):
        self.server.requests.append(self.path)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Connection", "close")
        self.end_headers()
        row = (json.dumps(dict(event, status="start", id="a" * 64, **{"from": "alpine"})) + "\n").encode()
        self.wfile.write(row[:31])
        self.wfile.flush()
        self.wfile.write(row[31:] + row)


with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    path = Path(home, "engine.sock")
    env = dict(HOME=home, PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{path}",
               DOCKER_API_VERSION="1.52", TZ="UTC")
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
                    result = subprocess.run([wick, *command, "--format", "json", *options], env=env,
                                            text=True, capture_output=True, timeout=10)
                    assert result.returncode == 0, result
                    assert [json.loads(line) for line in result.stdout.splitlines()] == [event, event], result
                    request = urlsplit(server.requests.pop())
                    assert request.path == "/v1.52/events", request
                    query = parse_qs(request.query)
                    if expected:
                        assert set(query) == {"filters"}, query
                        assert json.loads(query["filters"][0]) == expected, query
                    else:
                        assert query == {}, query
                for options, expected_query, expected_line in (
                    (["--since", "1700000000.123", "--until", "1700000001",
                      "--format", "{{.Action}} {{.Actor.Attributes.name}} {{.TimeNano}}"],
                     {"since": ["1700000000.123"], "until": ["1700000001"]},
                     "start app 1700000000123000000"),
                    (["--since", "2023-11-14T22:13:20Z", "--format", "{{json .}}"],
                     {"since": ["1700000000"]}, None),
                    ([], {}, "2023-11-14T22:13:20.123000000Z container start "
                     + "a" * 64 + " (image=alpine, name=app)"),
                ):
                    result = subprocess.run([wick, *command, *options], env=env,
                                            text=True, capture_output=True, timeout=10)
                    assert result.returncode == 0, result
                    assert parse_qs(urlsplit(server.requests.pop()).query) == expected_query
                    lines = result.stdout.splitlines()
                    if expected_line is None:
                        assert [json.loads(line) for line in lines] == [event, event], result
                    else:
                        assert lines == [expected_line, expected_line], result
                if shutil.which("docker"):
                    for options in ([], ["--format", ""], ["--format", "{{.Action}} {{.Actor.ID}}"],
                                    ["--since", "1700000000.123", "--until", "1700000001",
                                     "--format", "{{.TimeNano}}"]):
                        outputs = []
                        requests = []
                        for binary in (wick, "docker"):
                            result = subprocess.run([binary, *command, *options], env=env,
                                                    text=True, capture_output=True, timeout=10)
                            assert result.returncode == 0, result
                            outputs.append(result.stdout)
                            requests.append(parse_qs(urlsplit(server.requests.pop()).query))
                        assert outputs[0] == outputs[1], outputs
                        assert requests[0] == requests[1], requests
                for invalid in (["--filter", "event"], ["-f", "=start"], ["-f"], ["app"]):
                    result = subprocess.run([wick, *command, *invalid], env=env,
                                            text=True, capture_output=True, timeout=10)
                    assert result.returncode != 0, result
                assert not server.requests, server.requests
        finally:
            server.shutdown()
            worker.join()
print("Verified events aliases, filters, time bounds, formatting and malformed arguments")
