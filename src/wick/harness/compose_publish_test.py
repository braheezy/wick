"""Compose 5.8.1 publish, OCI image-spec v1.1.1. No external registry."""
import base64
import hashlib
import http.server
import json
import pathlib
import socket
import subprocess
import sys
import tempfile
import threading

from compose_menu_test import reply, request


class Registry(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.requests.append(("GET", self.path, b"", self.headers.get("Authorization")))
        data = self.server.sources.get(self.path)
        if data is None:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def receive(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.requests.append((self.command, self.path, data, self.headers.get("Authorization")))
        status = {"HEAD": 404, "POST": 202, "PUT": 201}[self.command]
        if (self.command == "PUT" and "/manifests/" in self.path and
                json.loads(data).get("artifactType") == "application/vnd.docker.compose.project"):
            status = getattr(self.server, "reject_modern", 201)
        self.send_response(status)
        self.send_header("Location", self.server.location)
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_HEAD = do_POST = do_PUT = receive


def verify(requests):
    assert all(auth is None for _, _, _, auth in requests)
    assert requests[-1][:2] == ("PUT", "/v2/demo/test/manifests/v1")
    manifest = json.loads(requests[-1][2])
    blobs = {path.split("digest=")[1]: data for method, path, data, _ in requests[:-1] if method == "PUT"}
    for desc in [manifest["config"], *manifest["layers"]]:
        data = base64.b64decode(desc["data"], validate=True)
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        assert len(data) == desc["size"] and digest == desc["digest"]
        assert blobs.pop(digest) == data
    assert not blobs
    return manifest


def test(binary, server, root):
    host = f"127.0.0.1:{server.server_port}"
    target = host + "/demo/test:v1"
    server.location = "/v2/demo/test/blobs/uploads/1234"
    source = b'name: demo\nservices:\n  app:\n    image: alpine:3\n    env_file: app.env\n    environment: ["ITEM=${ITEM:-default}"]\n'
    (root / "compose.yaml").write_bytes(source)
    (root / "app.env").write_bytes(b"KEY=file-value\n")
    env = dict(HOME=str(root), DOCKER_CONFIG=str(root), DOCKER_HOST=f"unix://{root}/sock", ITEM="host-value")

    def run(*args, success=True):
        server.requests = []
        result = subprocess.run([binary, "compose", *args, target], env=env, cwd=root,
                                capture_output=True, timeout=10)
        assert (result.returncode == 0) == success, (args, result.stderr)
        assert b"host-value" not in repr(server.requests).encode()
        return server.requests

    local = ("publish", "--insecure-registry")
    assert not run(*local, "--dry-run")
    assert not run(*local, success=False)
    assert not run("publish", "-y", success=False)
    assert not run(*local, "-y", "--oci-version=bad", success=False)
    doc = verify(run(*local, "-y"))
    assert doc["artifactType"] == "application/vnd.docker.compose.project"
    assert len(doc["layers"]) == 1 and base64.b64decode(doc["layers"][0]["data"]) == source
    for code in [401, 403, 407, 500]:
        server.reject_modern = code
        failed = run(*local, "-y", success=False)
        assert sum("/manifests/" in r[1] for r in failed) == 1
    server.reject_modern = 415
    failed = run(*local, "-y", "--oci-version=1.1", success=False)
    assert sum("/manifests/" in r[1] for r in failed) == 1
    retried = run(*local, "-y")
    assert retried[-2][:2] == retried[-1][:2] == ("PUT", "/v2/demo/test/manifests/v1")
    first = json.loads(retried[-2][2])
    fallback = verify(retried[:-2] + retried[-1:])
    assert first["layers"] == fallback["layers"] and "artifactType" not in fallback
    assert fallback["config"]["mediaType"] == "application/vnd.docker.compose.config.empty.v1+json"
    del server.reject_modern
    doc = verify(run("--insecure-registry", host, "publish", "-y", "--oci-version=1.0", "--with-env"))
    assert "artifactType" not in doc
    files = {layer["mediaType"]: layer for layer in doc["layers"]}
    file = files["application/vnd.docker.compose.envfile"]
    assert base64.b64decode(file["data"]) == b"KEY=file-value\n"
    assert file["annotations"]["com.docker.compose.envfile"].encode() in base64.b64decode(files["application/vnd.docker.compose.file+yaml"]["data"])
    (root / "compose.yaml").write_bytes(source + b"---\nservices: {worker: {image: alpine, env_file: app.env}}\n")
    doc = verify(run(*local, "-y", "--with-env"))
    assert len(doc["layers"]) == 2
    contents = base64.b64decode(doc["layers"][-1]["data"])
    app, worker = map(json.loads, contents.split(b"\n---\n"))
    assert app["services"]["app"]["env_file"] == worker["services"]["worker"]["env_file"] != "app.env"
    (root / "compose.yaml").write_bytes(source)
    (root / "compose.yaml").write_bytes(source.replace(b"env_file: app.env",
        b"env_file: [{path: private.env, required: false}]") +
        b"jobs: {worker: {image: alpine, triggers: {manual: true}, env_file: app.env}}\n")
    optional = verify(run(*local, "-y", "--with-env"))
    assert len(optional["layers"]) == 2
    data = json.loads(base64.b64decode(optional["layers"][-1]["data"]))
    assert data["services"]["app"]["env_file"][0]["path"] != "private.env"
    assert data["jobs"]["worker"]["env_file"] == optional["layers"][0]["annotations"]["com.docker.compose.envfile"]
    (root / "compose.yaml").write_bytes(source)
    leaf = b"services: {base: {image: alpine:3}}\n"
    (root / "leaf.yaml").write_bytes(leaf)
    (root / "parent.yaml").write_text("services: {base: {extends: {file: leaf.yaml, service: base}}}")
    (root / "compose.yaml").write_text("""name: demo
services:
  app: {extends: {file: parent.yaml, service: base}}
  worker: {extends: {file: parent.yaml, service: base}}
""")
    doc = verify(run(*local, "-y"))
    main, parent, child = doc["layers"]
    for layer in (parent, child):
        assert layer["annotations"]["com.docker.compose.extends"] == "true"
    services = json.loads(base64.b64decode(main["data"]))["services"]
    for service in services.values():
        assert service["extends"]["file"] == parent["annotations"]["com.docker.compose.file"] != "parent.yaml"
    parent_spec = json.loads(base64.b64decode(parent["data"]))["services"]["base"]
    assert parent_spec["extends"]["file"] == child["annotations"]["com.docker.compose.file"] != "leaf.yaml"
    assert base64.b64decode(child["data"]) == leaf
    (root / "leaf.yaml").rename(root / "real.yaml")
    (root / "leaf.yaml").symlink_to("real.yaml")
    assert not run(*local, "-y", success=False)
    (root / "compose.yaml").write_bytes(source)
    (root / "app.env").unlink()
    (root / "app.env").symlink_to("compose.yaml")
    assert not run(*local, "-y", "--with-env", success=False)
    pinned = b"alpine@sha256:" + b"a" * 64
    (root / "compose.yaml").write_bytes(source.replace(b"alpine:3", pinned))
    doc = verify(run(*local, "-y", "--resolve-image-digests"))
    assert pinned in base64.b64decode(doc["layers"][-1]["data"])
    assert doc["layers"][-1]["annotations"]["com.docker.compose.file"] == "image-digests.yaml"
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(root / "sock"))
        listener.listen()
        listener.settimeout(5)
        path = root / "compose.yaml"
        project = """name: demo
services:
  app: {image: org/app, build: {context: ., tags: [org/app:dev, org/app:latest]}}
  extra: {profiles: [optional], image: org/worker:release, build: .}
  remote: {image: org/remote}
"""
        for invalid in ("  other: {build: .}", "jobs: {batch: {build: ., triggers: {manual: true}}}"):
            path.write_text(project + invalid)
            assert not run(*local, "--dry-run", success=False)
        path.write_text(project + "jobs: {batch: {image: org/batch, build: ., triggers: {manual: true}}}")
        assert not run(*local, "--dry-run")
        assert not run(*local, success=False)
        server.requests = []
        with subprocess.Popen([binary, "compose", *local, "-y", target], env=env, cwd=root,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                for tag, status in [("app/push?tag=latest", b'{"status":"Pushed"}'),
                                    ("app/push?tag=dev", b'{"error":"denied"}'),
                                    ("worker/push?tag=release", b'{"status":"Pushed"}')]:
                    conn, data = request(listener, "POST", "/v1.52/images/org/" + tag)
                    assert not data and not server.requests, server.requests
                    reply(conn, "200 OK", status)
                _, err = proc.communicate(timeout=5)
                assert proc.returncode == 0 and b"org/app:dev" in err, err
                verify(server.requests)
            finally:
                if proc.poll() is None:
                    proc.kill()
    application(server, root, host, run, local)
    (root / "compose.yaml").write_bytes(source.replace(b"alpine:3", pinned))
    server.location = "/v2/other/blobs/uploads/1234"
    assert [r[0] for r in run(*local, "-y", success=False)] == ["HEAD", "POST"]


def application(server, root, host, run, local):
    def digest(data):
        return "sha256:" + hashlib.sha256(data).hexdigest()

    def desc(kind, data):
        return {"mediaType": "application/vnd.oci.image." + kind,
                "digest": digest(data), "size": len(data)}

    config, layer = b'{"os":"linux","architecture":"arm64"}', b"layer fixture"
    child = json.dumps(dict(schemaVersion=2, mediaType="application/vnd.oci.image.manifest.v1+json",
                            config=desc("config.v1+json", config),
                            layers=[desc("layer.v1.tar", layer)])).encode()
    index = json.dumps(dict(schemaVersion=2, mediaType="application/vnd.oci.image.index.v1+json",
                            manifests=[desc("manifest.v1+json", child)])).encode()
    prefix = "/v2/source/image/"
    server.sources = {prefix + "manifests/latest": index,
                      prefix + "manifests/" + digest(child): child,
                      prefix + "blobs/" + digest(layer): layer,
                      prefix + "blobs/" + digest(config): config}
    image = host + "/source/image:latest"
    path = root / "compose.yaml"
    path.write_text(f"""name: demo
services:
  app: {{image: {image}}}
  other: {{profiles: [extra], image: {image}}}
jobs:
  batch: {{image: {image}, triggers: {{manual: true}}}}
""")
    assert not run(*local, "--app", "--dry-run")
    assert not run(*local, "--app", success=False)
    assert "artifactType" in verify(run(*local, "--app=false", "-y"))
    requests = run(*local, "--app", "-y")
    assert all(auth is None for _, _, _, auth in requests)
    gets = [url for op, url, _, _ in requests if op == "GET"]
    assert sorted(gets) == sorted(server.sources), gets
    puts = {url: data for op, url, data, _ in requests if op == "PUT"}
    base = "/v2/demo/test/manifests/"
    assert requests[-1][:2] == ("PUT", base + "v1")
    project = puts[base + "v1"]
    for raw in (child, index, project):
        assert puts[base + digest(raw)] == raw
    for data in (config, layer):
        assert any(url.endswith("digest=" + digest(data)) and body == data for url, body in puts.items())
    lock = base64.b64decode(json.loads(project)["layers"][-1]["data"])
    assert lock.count((image + "@" + digest(index)).encode()) == 3, lock
    referrer = requests[-2][2]
    assert requests[-2][1] == base + digest(referrer)
    app = json.loads(referrer)
    assert app["subject"]["digest"] == digest(project) and "data" not in app["subject"]
    assert app["subject"]["size"] == len(project)
    assert app["subject"]["artifactType"] == "application/vnd.docker.compose.project"
    assert app["mediaType"] == "application/vnd.oci.image.index.v1+json"
    assert [m["digest"] for m in app["manifests"]] == [digest(index)] * 3
    assert app["manifests"][0]["annotations"]["containerd.io/distribution.source.127.0.0.1"] == "source/image"
    server.reject_modern = 400
    recovered = run(*local, "--app", "-y")
    del server.reject_modern
    assert sorted(url for op, url, _, _ in recovered if op == "GET") == sorted(server.sources)
    subject = json.loads(recovered[-2][2])["subject"]
    assert subject["digest"] == digest(recovered[-1][2]) and "artifactType" not in subject
    legacy = run(*local, "--app=true", "--oci-version=1.0", "--resolve-image-digests", "-y")
    assert "artifactType" not in json.loads(legacy[-2][2])["subject"]
    assert "artifactType" not in json.loads(legacy[-1][2])
    server.sources[prefix + "blobs/" + digest(layer)] = b"!" * len(layer)
    failed = run(*local, "--app", "-y", success=False)
    assert not any(url.startswith(base) for op, url, _, _ in failed if op == "PUT")
    path.write_text(f"services: {{app: {{image: '{host}'}}}}")
    assert not run(*local, "--app", "-y", success=False)
    path.write_text("services: {app: {image: '127.0.0.1:1/private:v1'}}")
    assert not run(*local, "--app", "-y", success=False)
    path.write_text("services: {app: {build: .}}")
    assert not run(*local, "--app", "--dry-run", success=False)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp, http.server.HTTPServer(("127.0.0.1", 0), Registry) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            test(pathlib.Path(sys.argv[1]).resolve(), server, pathlib.Path(tmp))
        finally:
            server.shutdown()
