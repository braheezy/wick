"""Compare create and detached run alias requests with Docker CLI 29.10.2."""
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


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    container_id = "a" * 64

    def log_message(self, *args):
        pass

    def reply(self, status, body=b""):
        self.send_response(status)
        self.send_header("API-Version", "1.52")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_HEAD(self):
        assert self.path == "/_ping", self.path
        self.reply(200)

    def do_GET(self):
        assert self.path == "/_ping", self.path
        self.reply(200, b"OK")

    def do_POST(self):
        route = urlsplit(self.path).path
        if route in ("/create", "/containers/create", "/v1.52/containers/create"):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.server.requests.append(body)
            self.reply(201, json.dumps({"Id": self.container_id, "Warnings": []}).encode())
        elif route.endswith(f"/containers/{self.container_id}/wait"):
            self.reply(200, b'{"StatusCode":0}')
        else:
            assert route.endswith(f"/containers/{self.container_id}/start"), route
            self.server.starts += 1
            self.reply(204)


def exercise(wick, home):
    socket = home / "api.sock"
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{socket}")
    with socketserver.UnixStreamServer(str(socket), Engine) as server:
        server.requests = []
        server.starts = 0
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            for binary in ("docker", wick):
                for command in (("create",), ("container", "create"),
                                ("run", "-d"), ("container", "run", "-d")):
                    for spelling in ("--network-alias", "--net-alias"):
                        server.requests.clear()
                        server.starts = 0
                        network_flag = "--net" if spelling == "--net-alias" else "--network"
                        options = [network_flag, "team", spelling, "alpha",
                                   f"{spelling}=beta", "--ip", "172.20.0.12"]
                        args = [binary, *command, "--pull=never", *options, "alpine", "true"]
                        result = subprocess.run(args, env=env, cwd=home, text=True,
                                                timeout=10, capture_output=True)
                        assert result.returncode == 0, (args, result.stderr)
                        assert len(server.requests) == 1, (args, server.requests)
                        request = server.requests[0]
                        assert request["HostConfig"]["NetworkMode"] == "team"
                        endpoint = request["NetworkingConfig"]["EndpointsConfig"]["team"]
                        assert endpoint["Aliases"] == ["alpha", "beta"], endpoint
                        assert endpoint["IPAMConfig"]["IPv4Address"] == "172.20.0.12"
                        assert server.starts == int("run" in command)
                for network in ("default", "host", "none", "bridge"):
                    server.requests.clear()
                    result = subprocess.run(
                        [binary, "create", "--network", network, "--network-alias", "alpha", "alpine"],
                        env=env, cwd=home, capture_output=True, text=True, timeout=10)
                    assert result.returncode and not server.requests, (binary, network, result)
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as root:
        exercise(Path(sys.argv[1]).resolve(), Path(root))
    print("All Docker create and run alias spellings matched endpoint requests and start behavior")
