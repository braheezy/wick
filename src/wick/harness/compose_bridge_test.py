"""Exercise Bridge with a disposable Engine and no external images."""
import io
import json
import tarfile
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import reply, request, snapshot


def exercise(binary, home, listener):
    env = dict(HOME=str(home), DOCKER_CONFIG=str(home), PATH=os.environ["PATH"],
               DOCKER_HOST=f"unix://{home}/sock")
    def invoke(*args, responses=(), fail=False):
        with subprocess.Popen([binary, "compose", "bridge", "transformations", *args], cwd=home,
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                for route, status, body in responses:
                    conn, data = request(listener, "GET", "/v1.52/images/" + route)
                    assert data == b""
                    reply(conn, status, body)
                stdout, stderr = proc.communicate(timeout=5)
                assert bool(proc.returncode) == fail, (args, stdout, stderr)
                return stdout
            finally:
                if proc.poll() is None:
                    proc.kill()


    route = "json?filters=%7B%22label%22%3A%7B%22com.docker.compose.bridge%3Dtransformation%22%3Atrue%7D%7D"
    image = dict(Id="sha256:" + "1"*64, RepoTags=["demo/transform:latest"], Size=12345678)
    ok = [(route, "200 OK", json.dumps([image]).encode())]
    assert invoke("ls", "-q", responses=ok) == b"demo/transform:latest\n"
    assert json.loads(invoke("list", "--format=json", responses=ok))[0]["Id"] == image["Id"]
    assert invoke("list", responses=ok).splitlines()[1].split() == [
        b"111111111111", b"demo/transform", b"latest", b"12.3MB"]
    invoke("list", "--dry-run", fail=True)
    invoke("create", "--dry-run", "dry", fail=True)
    assert not (home / "dry").exists()
    assert invoke("--dry-run", "ls", "--dry-run=false", "-q", responses=ok) == b"demo/transform:latest\n"
    for args in (["--dry-run", "bridge", "transformations", "ls"],
                 ["bridge", "--dry-run", "transformations", "list"],
                 ["bridge", "transformations", "ls", "--dry-run=true"],
                 ["bridge", "convert", "--dry-run"]):
        result = subprocess.run([binary, "compose", *args], cwd=home, env=env, capture_output=True, timeout=5)
        assert result.returncode and b"dry run" in result.stderr.lower(), result


    def archive(files, mode="w"):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode=mode) as tar:
            for path, data in files.items():
                info = tarfile.TarInfo(path)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
        return buf.getvalue()

    def saved(path):
        image = archive({"manifest.json": b'[{"Layers":["base","update"]}]',
                         "base": archive({"./templates/nested/item": b"old", "other": b"skip"}),
                         "update": archive({path: b"new"}, "w:gz")})
        return [("get?names=demo%2Ftransform%3Alatest", "200 OK", image)]

    ok = saved("templates/nested/item")
    assert invoke("create", "--dry-run=false", "-f", "demo/transform", "project", responses=ok) == (
        f'Transformer created in "{home}/project"\n'.encode())
    assert (home / "project/templates/nested/item").read_bytes() == b"new"
    assert (home / "project/Dockerfile").read_text() == (
        "FROM docker/compose-bridge-transformer\nLABEL com.docker.compose.bridge=transformation\n"
        "COPY templates /templates\n")
    assert not (home / "project/other").exists()
    invoke("create", "--from=demo/transform", "project", responses=ok, fail=True)
    invoke("create", "--from=demo/transform", "bad", responses=saved("templates/../../escape"), fail=True)
    assert not (home / "bad").exists() and not (home / "escape").exists()


    for flags in ([], ["--dry-run"], ["--dry-run=false", '{"Args":["private"]}']):
        hook = subprocess.run([binary, "compose", "--verbose", "docker-cli-plugin-hooks", *flags],
                              cwd=home, env=env, capture_output=True, timeout=5)
        assert hook.returncode == 0 and not hook.stdout and not hook.stderr, hook

    (home / "compose.yaml").write_text("""name: demo
services:
  app:
    image: nginx
    configs: [settings, region]
    expose: ["80", "100-102/udp"]
    ports: ["8080:80", "8443:443"]
  local:
    build: .
    ports: ["9000"]
configs:
  settings: {file: ./data/settings}
  region: {environment: BRIDGE_REGION}
""")
    env["BRIDGE_REGION"] = "sample-region"
    (home / "files").mkdir()
    (home / "files/settings").write_text("sample-settings")
    (home / "data").symlink_to(home / "files")
    result = subprocess.run([binary, "compose", "bridge", "convert"], cwd=home, env=env,
                            capture_output=True, timeout=5)
    assert result.returncode and not (home / "out").exists(), result
    (home / "data").unlink()
    (home / "files").rename(home / "data")
    (home / "templates").mkdir()
    (home / "templates/input.tmpl").write_text("template")
    output = home / "converted"
    output.mkdir()
    (output / "keep").write_text("untouched")
    for flags in (["--dry-run"], ["-o", "converted"]):
        result = subprocess.run([binary, "compose", "bridge", "convert", *flags],
                                cwd=home, env=env, capture_output=True, timeout=5)
        assert result.returncode, result

    # A failed inspection or malformed port must stop before pulling or transforming.
    for status, payload in (("500 Internal Server Error", {}),
                            ("200 OK", {"Config": {"ExposedPorts": {"65536/tcp": {}}}})):
        with subprocess.Popen([binary, "compose", "bridge", "convert", "-y"], cwd=home,
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/images/nginx/json")
                reply(conn, status, json.dumps(payload).encode())
                out, err = proc.communicate(timeout=5)
                assert proc.returncode and not (home / "out").exists(), (out, err)
            finally:
                if proc.poll() is None:
                    proc.kill()

    def convert(failure=False, traversal=False):
        flags = ["--dry-run=false", "--templates", "templates", "-o", "converted", "--yes", "-t", "demo:tag"]
        if not failure and not traversal:
            flags += ["--transformation", "second"]
        with subprocess.Popen([binary, "compose", "bridge", "convert", *flags], cwd=home,
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/images/nginx/json")
                if failure:
                    reply(conn, "404 Not Found", b"{}")
                    conn, _ = request(listener, "POST", "/v1.52/images/create?fromImage=nginx&tag=latest")
                    reply(conn, "200 OK", b'{"status":"Digest: sha256:' + b'b' * 64 + b'"}\n')
                    conn, _ = request(listener, "GET", "/v1.52/images/nginx/json")
                reply(conn, "200 OK", json.dumps(dict(Config=dict(ExposedPorts={
                    "80/tcp": {}, "5353/udp": {}, "5353/tcp": {}}))).encode())
                conn, _ = request(listener, "GET", "/v1.52/images/demo-local/json")
                reply(conn, "404 Not Found", b"{}")
                for name in (["demo:tag"] if failure or traversal else ["demo:tag", "second"]):
                    state = snapshot()
                    state.update(volumes=True, inline_configs=True, containers=[])
                    state["images"][0]["name"] = name
                    conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1?images=" + name)
                    reply(conn, "200 OK", json.dumps(state).encode())
                    conn, data = request(listener, "POST", "/v1.52/containers/create")
                    config = json.loads(data)
                    assert config["Image"] == name and config["WickBridgeOutput"]
                    assert config["HostConfig"] == {"NetworkMode": "none"}
                    inputs = {row["target"]: row["content"] for row in config["WickConfigs"]}
                    model = inputs["/in/compose.yaml"]
                    assert "sample-settings" in model and "sample-region" in model, model
                    assert "nginx" in model and "demo-local" in model, model
                    assert model.count("5353") == 1 and "100-102/udp" in model, model
                    entries = [line.strip()[2:].strip(chr(34) + chr(39)) for line in model.splitlines()
                               if line.strip().startswith("- ")]
                    for port in ("80", "443", "5353", "9000"):
                        assert entries.count(port) == 1, model
                    assert inputs["/templates/input.tmpl"] == "template"
                    prefix = "/v1.52/containers/" + "a"*64
                    reply(conn, "201 Created", json.dumps(dict(Id="a"*64)).encode())
                    conn, _ = request(listener, "POST", prefix + "/start")
                    reply(conn, "204 No Content")
                    conn, _ = request(listener, "POST", prefix + "/wait?condition=not-running")
                    reply(conn, "200 OK", json.dumps(dict(StatusCode=int(failure))).encode())
                    if not failure:
                        conn, _ = request(listener, "GET", prefix + "/archive?path=%2Fout")
                        path = "out/../escape" if traversal else "out/k8s/" + name.split(":")[0] + ".yaml"
                        reply(conn, "200 OK", archive({path: b"kind: Deployment"}))
                    conn, _ = request(listener, "DELETE", prefix + "?force=1")
                    reply(conn, "204 No Content")
                stdout, stderr = proc.communicate(timeout=5)
                assert bool(proc.returncode) == (failure or traversal), (stdout, stderr)
                assert b"demo-local missing locally" in stderr, stderr
            finally:
                if proc.poll() is None:
                    proc.kill()
                elif proc.returncode and not proc.stderr.closed:
                    print(proc.stderr.read(), file=sys.stderr)

    for enabled in ("true", "false"):
        with subprocess.Popen([binary, "compose", "--verbose=" + enabled, "ps"],
                              cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
            reply(conn, "200 OK", json.dumps(snapshot()).encode())
            stdout, stderr = proc.communicate(timeout=5)
            assert not proc.returncode and b"NAME" in stdout, (stdout, stderr)
            assert (b"selected services" in stderr) == (enabled == "true"), stderr
    convert(failure=True)
    convert(traversal=True)
    assert not (home / "escape").exists() and not (output / "k8s").exists()
    convert()
    assert (output / "keep").read_text() == "untouched"
    for name in ("demo", "second"):
        assert (output / "k8s" / (name + ".yaml")).read_text() == "kind: Deployment"


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        home = Path(directory)
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), home, listener)
