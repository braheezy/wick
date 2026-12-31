"""Compare full digest resolution and locks with pinned Compose on a disposable Engine socket."""
import base64
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler

DIGEST = "sha256:" + "a" * 64
PINNED = "sha256:" + "b" * 64


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.reply()

    def do_HEAD(self):
        self.reply()

    def reply(self):
        if self.path == "/_ping":
            data = b"OK"
            status = 200
        else:
            route = self.path.removeprefix("/v1.52")
            self.server.seen.append(route)
            self.server.auth = self.headers.get("X-Registry-Auth")
            status = 404 if "missing" in route else 200
            digest = "invalid" if self.server.bad_digest else DIGEST
            data = json.dumps({"Descriptor": {"digest": digest}, "Platforms": []}).encode()
        self.send_response(status)
        self.send_header("API-Version", "1.52")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)


binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/tmp") as temp:
    root = Path(temp)
    sock = root / "api.sock"
    env = dict(HOME=temp, PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    (root / "compose.yaml").write_text(f"""services:
  app: {{image: alpine:3}}
  alias: {{image: docker.io/library/alpine:3}}
  build: {{build: .}}
  pinned: {{image: alpine@{PINNED}}}
  tagged: {{image: alpine:3@{PINNED}}}
  disabled: {{image: missing, profiles: [dev]}}
""")
    with socketserver.UnixStreamServer(str(sock), Engine) as server:
        server.seen = []
        server.bad_digest = False
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def invoke(cli, *flags, fail=False):
            server.seen.clear()
            result = subprocess.run([*cli, "config", *flags], cwd=root, env=env,
                                    capture_output=True, text=True, timeout=20)
            assert bool(result.returncode) == fail, (result.stdout, result.stderr)
            invoke.stderr = result.stderr
            return result.stdout

        native = [binary, "compose"]
        reference = [os.environ.get("WICK_COMPOSE_REFERENCE", "docker-compose")]
        for targets in ([], ["app"], ["pinned", "tagged"], ["build"]):
            flags = ["--lock-image-digests", "--format", "json", *targets]
            expected = json.loads(invoke(reference, *flags))
            actual = json.loads(invoke(native, *flags))
            assert actual == expected, (actual, expected)
            assert server.seen == (["/distribution/docker.io/library/alpine:3/json"]
                                   if not targets or targets == ["app"] else [])

        for targets in ([], ["app"], ["pinned", "tagged"], ["build"]):
            flags = ["--resolve-image-digests", "--format", "json", *targets]
            expected = json.loads(invoke(reference, *flags).replace("/private/tmp/", "/tmp/"))
            actual = json.loads(invoke(native, *flags).replace("/private/tmp/", "/tmp/"))
            assert actual == expected, (actual, expected)
            assert server.seen == (["/distribution/docker.io/library/alpine:3/json"]
                                   if not targets or targets == ["app"] else [])
        assert invoke(native, "--resolve-image-digests=false", "--format", "json")
        assert server.seen == []
        for selector in ("--images", "--services", "--profiles", "--hash=*", "--environment"):
            invoke(native, "--resolve-image-digests", selector, "--format", "json")
            assert server.seen == [], selector
            assert invoke(native, "--resolve-image-digests", selector, "-q") == ""
            assert server.seen == [], selector
        assert invoke(native, "--resolve-image-digests", "-q") == ""
        assert len(server.seen) == 1
        assert invoke(native, "--resolve-image-digests", "-o", "resolved.yaml") == ""
        previous = (root / "resolved.yaml").read_bytes()
        assert b"name: " in previous and b"services:" in previous
        assert invoke(native, "--resolve-image-digests", "-o", "resolved.yaml", "disabled",
                      fail=True) == ""
        assert (root / "resolved.yaml").read_bytes() == previous
        server.bad_digest = True
        assert invoke(native, "--resolve-image-digests", "-o", "resolved.yaml", fail=True) == ""
        assert (root / "resolved.yaml").read_bytes() == previous
        server.bad_digest = False
        assert invoke(native, "--resolve-image-digests=bad", fail=True) == ""
        assert server.seen == []
        assert invoke(native, "--lock-image-digests", "--format", "yaml", "-o", "lock.yaml") == ""
        merged = subprocess.run([*native, "-f", "compose.yaml", "-f", "lock.yaml",
                                 "config", "--format", "json"], cwd=root, env=env,
                                capture_output=True, text=True, check=True)
        assert json.loads(merged.stdout)["services"]["app"]["image"] == (
            "docker.io/library/alpine:3@" + DIGEST)
        assert invoke(native, "--lock-image-digests=false", "--format", "json")
        assert server.seen == []
        assert invoke(native, "--lock-image-digests", "--images")
        assert server.seen == []
        assert invoke(native, "--lock-image-digests", "--quiet") == ""
        assert len(server.seen) == 1
        previous = (root / "lock.yaml").read_bytes()
        assert invoke(native, "--lock-image-digests", "--output", "lock.yaml", "disabled",
                      fail=True) == ""
        assert (root / "lock.yaml").read_bytes() == previous
        server.bad_digest = True
        assert invoke(native, "--lock-image-digests", "-o", "lock.yaml", "app", fail=True) == ""
        assert (root / "lock.yaml").read_bytes() == previous
        server.bad_digest = False
        config = root / ".docker"
        config.mkdir(exist_ok=True)
        (config / "config.json").write_text(json.dumps({"auths": {
            "https://index.docker.io/v1/": {"auth": base64.b64encode(b"fixture:dummy").decode()}
        }}))
        for flag in ("--lock-image-digests", "--resolve-image-digests"):
            invoke(native, flag, "app")
            credentials = json.loads(base64.urlsafe_b64decode(server.auth))
            assert credentials == {"username": "fixture", "password": "dummy",
                                   "serveraddress": "https://index.docker.io/v1/"}
        assert invoke(native, "--lock-image-digests=bad", fail=True) == ""
        assert server.seen == []
        (root / "compose.yaml").write_text("""name: demo
services: {api: {image: alpine:3}}
jobs:
  archive: {image: busybox, triggers: {manual: true}}
  inactive: {image: missing, profiles: [dev], triggers: {manual: true}}
""")
        for flag in ("--lock-image-digests", "--resolve-image-digests"):
            expected = json.loads(invoke(reference, flag, "--format", "json"))
            actual = json.loads(invoke(native, flag, "--format", "json"))
            assert actual == expected, (actual, expected)
            assert len(server.seen) == 2
        assert "jobs:" in invoke(native, "--lock-image-digests", "--format", "yaml")
        for project in ("""name: demo
services:
  app:
    image: alpine:3
    volumes: [{type: image, source: alpine:3, target: /parent}]
    pre_start:
      - command: echo prepare
      - image: busybox
        command: [echo, check]
        per_replica: true
        volumes: [{type: image, source: org/tools:1, target: /tools}]
""", """name: demo
jobs:
  batch: {image: alpine:3, triggers: {manual: true}}
"""):
            (root / "compose.yaml").write_text(project)
            for mode in ([], ["--no-interpolate"], ["--no-interpolate", "--no-normalize"]):
                for flag in ("--lock-image-digests", "--resolve-image-digests"):
                    args = [flag, "--format=json", *mode]
                    expected = json.loads(invoke(reference, *args))
                    warning = "pre_start" in invoke.stderr
                    actual = json.loads(invoke(native, *args))
                    assert actual == expected, (args, actual, expected)
                    assert ("pre_start" in invoke.stderr) == warning, invoke.stderr
                    assert len(server.seen) == len(set(server.seen)), server.seen
        (root / "compose.yaml").write_text("""name: demo
services: {web: {build: .}}
jobs:
  worker: {build: ., triggers: {manual: true}}
  disabled: {build: ., profiles: [extra], triggers: {manual: true}}
""")
        for extra in ([], ["--compatibility"], ["--profile", "extra"]):
            for target in ([], ["web"]):
                args = ["--images", *target]
                expected = invoke([*reference, *extra], *args)
                actual = invoke([*native, *extra], *args)
                assert sorted(actual.splitlines()) == sorted(expected.splitlines()), (extra, actual, expected)
                assert not server.seen
        for field in ("pre_start: wrong", "pre_start: [wrong]", "volumes: [{type: image, target: /data}]"):
            (root / "compose.yaml").write_text(f"services: {{app: {{image: alpine, {field}}}}}")
            invoke(native, "--no-interpolate", "--resolve-image-digests", fail=True)
            assert not server.seen and "panic" not in invoke.stderr, invoke.stderr
        server.shutdown()
    assert not (root / ".wick").exists()
print("Compose digest resolution and locks match the pinned client on a disposable socket")
