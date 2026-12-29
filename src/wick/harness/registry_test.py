"""Docker credential handoff to a disposable Unix socket. No real registry."""
import base64
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlsplit

registry = "registry.gitlab.com"
repository = registry + "/group/team/project/image"
binary = Path(sys.argv[1]).resolve()


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, code, data):
        self.send_response(code)
        self.send_header("API-Version", "1.52")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        expected = "Basic " + base64.b64encode(b"fixture:dummy-pass").decode()
        ok = self.path == "/v2/" and self.headers.get("Authorization") == expected
        self.reply(200 if ok else 401, b"{}")

    def do_POST(self):
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if url.path.endswith("/images/create"):
            ref = parse_qs(url.query)["fromImage"][0]
            auth = json.loads(base64.urlsafe_b64decode(self.headers["X-Registry-Auth"]))
            self.server.seen.append((ref, auth))
            self.reply(200, b'{"status":"Digest: sha256:' + b"a" * 64 + b'"}\n')
        else:
            self.reply(404, b'{"message":"No such image"}')


with tempfile.TemporaryDirectory(dir="/tmp") as temp:
    home = Path(temp)
    sock = home / "api.sock"
    env = dict(HOME=temp, PATH=temp + ":" + os.environ["PATH"],
               DOCKER_HOST=f"unix://{sock}")
    with socketserver.UnixStreamServer(str(sock), Engine) as server:
        server.seen = []
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def pull(password, native=False):
            server.seen.clear()
            args = ["run", "--rm"] if native else ["pull"]
            result = subprocess.run([binary, *args, repository + ":ci"], env=env,
                                    capture_output=True, text=True, timeout=10)
            # Native run retries create after pull. The fake has no containers.
            assert native or result.returncode == 0, result.stderr
            assert len(server.seen) == 1, result.stderr
            ref, auth = server.seen[0]
            assert ref == repository
            if password:
                assert auth["serveraddress"] == registry
                assert auth["username"] == "fixture"
                assert auth["password"] == password
                assert password not in result.stdout + result.stderr
            else:
                assert not auth.get("password")

        config = home / ".docker/config.json"
        config.parent.mkdir()
        config.write_text(json.dumps({"auths": {"other": {}}}))
        with HTTPServer(("127.0.0.1", 0), Engine) as mock:
            threading.Thread(target=mock.serve_forever, daemon=True).start()
            endpoint = "127.0.0.1:" + str(mock.server_port)
            subprocess.run([binary, "login", "-u", "fixture", "--password-stdin", endpoint],
                           input="dummy-pass\n", text=True, env=env, check=True, timeout=10)
            mock.shutdown()
        saved = json.loads(config.read_text())
        saved["auths"][registry] = saved["auths"].pop(endpoint)
        config.write_text(json.dumps(saved))
        assert "other" in json.loads(config.read_text())["auths"]
        pull("dummy-pass")
        pull("dummy-pass", native=True)
        subprocess.run([binary, "logout", registry], env=env, check=True, timeout=10)
        pull(None)
        env["DOCKER_CONFIG"] = str(home / "alternate")
        alternate = Path(env["DOCKER_CONFIG"])
        alternate.mkdir()
        helper = home / "docker-credential-fixture"
        helper.write_text("""#!/bin/sh
read host
test "$1:$host" = "get:registry.gitlab.com" || exit 1
echo '{"Username":"fixture","Secret":"helper-pass"}'
""")
        helper.chmod(0o700)
        for settings in ({"credHelpers": {registry: "fixture"}}, {"credsStore": "fixture"}):
            (alternate / "config.json").write_text(json.dumps(settings))
            pull("helper-pass")
        server.shutdown()
