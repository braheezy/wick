"""Compare link and volume removal routing with pinned Docker on a disposable socket."""
import http.server
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, unquote, urlsplit


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body=b''):
        self.send_response(status)
        self.send_header("API-Version", "1.52")
        self.send_header("Ostype", "linux")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/json")
        self.send_header("Connection", "close")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_HEAD(self):
        self.reply(200)

    def do_GET(self):
        self.reply(200)

    def do_DELETE(self):
        route = urlsplit(self.path)
        target = unquote(route.path).split("/containers/", 1)[1]
        query = parse_qs(route.query)
        self.server.requests.append((target, query))
        if query.get("link") == ["1"] and target != "app/existing":
            self.reply(409, b'{"message":"cannot remove the default name of the container"}')
        else:
            self.reply(204)

    def log_message(self, *_):
        pass


wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    sock = str(Path(home) / "sock")
    env = dict(HOME=home, PATH=os.environ["PATH"], DOCKER_HOST="unix://" + sock)
    with socketserver.UnixStreamServer(sock, Handler) as server:
        server.requests = []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for client in (wick, "docker"):
                for command in (("rm",), ("container", "rm"), ("container", "remove")):
                    for args, query in (
                        (("--link", "app"), {"link": ["1"]}),
                        (("-fl", "app"), {"force": ["1"], "link": ["1"]}),
                        (("--link=true", "app"), {"link": ["1"]}),
                        (("--link", "--link=false", "app"), {}),
                        (("--link=false", "--force", "app"), {"force": ["1"]}),
                        (("--link=false", "--link", "app"), {"link": ["1"]}),
                        (("--link", "app/alias"), {"link": ["1"]}),
                        (("--link", "/app/alias"), {"link": ["1"]}),
                        (("--link", "app/existing"), {"link": ["1"]}),
                    ):
                        before = len(server.requests)
                        result = subprocess.run([client, *command, *args], env=env,
                                                capture_output=True, text=True, timeout=10)
                        assert server.requests[before:] == [(args[-1].lstrip("/"), query)], server.requests
                        if "link" in query and args[-1] != "app/existing":
                            assert result.returncode != 0 and not result.stdout, result
                        else:
                            assert result.returncode == 0 and result.stdout.strip() == args[-1], result
                for command in (("rm",), ("container", "rm"), ("container", "remove")):
                    for args, query in (
                        (("-v", "app"), {"v": ["1"]}),
                        (("--volumes", "app"), {"v": ["1"]}),
                        (("-fv", "app"), {"force": ["1"], "v": ["1"]}),
                        (("--volumes=true", "app"), {"v": ["1"]}),
                        (("--volumes", "--volumes=false", "app"), {}),
                        (("--volumes=false", "--volumes", "app"), {"v": ["1"]}),
                        (("-lv", "app"), {"link": ["1"], "v": ["1"]}),
                    ):
                        before = len(server.requests)
                        result = subprocess.run([client, *command, *args], env=env,
                                                capture_output=True, text=True, timeout=10)
                        assert server.requests[before:] == [("app", query)], server.requests
                        if "link" in query:
                            assert result.returncode != 0 and not result.stdout, result
                        else:
                            assert result.returncode == 0 and result.stdout.strip() == "app", result
                before = len(server.requests)
                result = subprocess.run([client, "rm", "-v", "app", "other"], env=env,
                                        capture_output=True, text=True, timeout=10)
                assert result.returncode == 0, result
                assert sorted(result.stdout.splitlines()) == ["app", "other"], result
                assert sorted(server.requests[before:]) == [("app", {"v": ["1"]}),
                                                            ("other", {"v": ["1"]})]
                before = len(server.requests)
                result = subprocess.run([client, "rm", "--link", "app", "app/existing"],
                                        env=env, capture_output=True, text=True, timeout=10)
                assert result.returncode != 0 and result.stdout.strip() == "app/existing", result
                assert sorted(server.requests[before:]) == [
                    ("app", {"link": ["1"]}), ("app/existing", {"link": ["1"]})
                ], server.requests
        finally:
            server.shutdown()
            thread.join()
print("Verified Docker rm link and volume wire routing and response handling")
