"""Compare network ID presentation with Docker CLI 29.10.2 on a disposable socket."""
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


NETWORK_ID = "0123456789abcdef" * 4
NETWORK = dict(Id=NETWORK_ID, Name="fixture-network", Driver="bridge", Scope="local")


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, value, code=200):
        data = json.dumps(value).encode()
        self.send_response(code)
        self.send_header("API-Version", "1.52")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def do_HEAD(self):
        assert self.path == "/_ping", self.path
        self.reply("OK")

    def do_POST(self):
        assert self.path in ("/networks/create", "/v1.52/networks/create"), self.path
        self.server.creates.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.reply(dict(Id=NETWORK_ID, Warning=""), 201)

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/_ping":
            self.reply("OK")
            return
        assert url.path in ("/networks", "/v1.52/networks"), self.path
        filters = json.loads(parse_qs(url.query).get("filters", ["{}"])[0])
        assert set(filters) <= {"name"}, filters
        values = filters.get("name", {})
        self.reply([NETWORK] if not values or NETWORK["Name"] in values else [])


def exercise(binary, root):
    sock = root / "api.sock"
    env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    with socketserver.UnixStreamServer(str(sock), Engine) as server:
        server.creates = []
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            def run(prefix, *args):
                return subprocess.check_output([prefix, "network", *args], env=env,
                                               text=True, timeout=10).strip()

            for prefix in ("docker", binary):
                assert run(prefix, "create", "--scope=local", "--attachable=false", "--attachable",
                           "--ipv4=true", "--ipam-driver=default", "--subnet=172.27.0.0/24",
                           "--ip-range", "172.27.0.64/28", "--gateway", "172.27.0.2",
                           "--aux-address", "router=172.27.0.64", "--aux-address=db=172.27.0.72",
                           "-o", "com.docker.network.bridge.host_binding_ipv4=127.0.0.1",
                           "--label", "team=test", "lab") == NETWORK_ID
            stock, native = server.creates
            for key in ("Name", "Scope", "Attachable", "EnableIPv4", "Options", "Labels"):
                assert stock[key] == native[key], (key, stock, native)
            for key in ("Driver", "Config"):
                assert stock["IPAM"][key] == native["IPAM"][key], (stock, native)
            assert "--ip-range" in run(binary, "create", "--help")
            for bad in (["--ip-range=172.27.0.0/24"], ["--ipv4=false"], ["--scope=swarm"],
                        ["--subnet=172.27.0.0/24", "--ip-range=172.28.0.0/24"],
                        ["--subnet=172.27.0.0/24", "--aux-address=bad=172.27.0.1"],
                        ["--ipam-driver=custom"], ["-o", "unsupported=1"]):
                result = subprocess.run([binary, "network", "create", *bad, "bad"], env=env,
                                        capture_output=True, timeout=10)
                assert result.returncode and len(server.creates) == 2, bad
            for prefix in ("docker", binary):
                for flags, expected in (
                    ((), NETWORK_ID[:12]),
                    (("--no-trunc",), NETWORK_ID),
                    (("--no-trunc=true",), NETWORK_ID),
                    (("--no-trunc=false",), NETWORK_ID[:12]),
                    (("--no-trunc", "--no-trunc=false"), NETWORK_ID[:12]),
                    (("--no-trunc=false", "--no-trunc"), NETWORK_ID),
                ):
                    header, row = run(prefix, "ls", *flags).splitlines()
                    assert header.split() == ["NETWORK", "ID", "NAME", "DRIVER", "SCOPE"], header
                    assert row.split() == [expected, NETWORK["Name"], "bridge", "local"], row
                    assert run(prefix, "list", *flags, "-q") == expected
                    assert run(prefix, "ls", *flags, "--format", "{{.ID}} {{.Name}}") == (
                        f"{expected} {NETWORK['Name']}")
                    assert json.loads(run(prefix, "ls", *flags, "--format=json"))["ID"] == expected
                assert run(prefix, "ls", "--no-trunc", "-q", "--filter", "name=fixture-network") == NETWORK_ID
                assert run(prefix, "ls", "--no-trunc", "-q", "--filter", "name=missing") == ""
                header = run(prefix, "ls", "--no-trunc", "--filter", "name=missing")
                assert header.split() == ["NETWORK", "ID", "NAME", "DRIVER", "SCOPE"], header
            assert run(binary, "ls", "--format", "{{.Id}}") == NETWORK_ID
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as root:
        exercise(Path(sys.argv[1]).resolve(), Path(root))
    print("Network create IPAM, bridge options, list ID truncation, aliases, formatting and filters passed")
