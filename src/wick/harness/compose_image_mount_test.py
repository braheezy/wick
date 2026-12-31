"""Exercise Compose image mounts with a disposable Wick pool socket."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import IDENTITY, IMAGE, reply, request, snapshot


def exercise(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    base = [binary, "compose", "-p", "demo", "--progress=plain"]
    mounted = "busybox:1.37"
    project = f"""services:
  web:
    image: {IMAGE}
    volumes:
      - type: image
        source: {mounted}
        target: /opt/../tools//
        image: {{subpath: bin}}
      - {{type: image, source: {mounted}, target: /base}}
"""
    file = home / "compose.yaml"
    file.write_text(project)
    state = dict(snapshot(), containers=[], image_mounts=True, multiple_mounts=True)

    def read(name, digest):
        conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1?images=" + name)
        reply(conn, "200 OK", json.dumps(dict(state, images=[dict(name=name, digest=digest)])).encode())

    def create(digest, supported=True):
        state["image_mounts"] = supported
        with subprocess.Popen([*base, "create"], cwd=home, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as proc:
            try:
                read(IMAGE, "a" * 64)
                if not supported:
                    out, err = proc.communicate(timeout=4)
                    assert proc.returncode, (out, err)
                    return
                read(mounted, digest)
                read(IMAGE, "a" * 64)
                conn, body = request(listener, "POST", "/v1.52/wick/prepare")
                assert body.decode() == mounted, body
                reply(conn, "204 No Content")
                conn, body = request(listener, "POST", "/v1.52/containers/create?name=demo-web-1")
                reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
                out, err = proc.communicate(timeout=5)
                assert proc.returncode == 0, (out, err)
                payload = json.loads(body)
                mounts = payload["HostConfig"]["Mounts"]
                assert len(mounts) == 2
                for m, path in zip(mounts, ("bin", "")):
                    assert m["Type"] == "image" and m["Source"] == mounted and m["ReadOnly"], m
                    assert m["ImageOptions"] == {"Subpath": path, "WickManifest": digest}, m
                return payload["WickCompose"]["hash"]
            finally:
                if proc.poll() is None:
                    proc.kill()

    create(None, supported=False)
    assert create("b" * 64) != create("c" * 64)
    for bad in ("../bin", "/bin", "a//b", "."):
        file.write_text(project.replace("subpath: bin", f"subpath: {bad}"))
        result = subprocess.run([*base, "config"], cwd=home, env=env, timeout=4, capture_output=True)
        assert result.returncode, bad
    file.write_text(project.replace(IMAGE, "alpine@sha256:" + "d" * 64)
                    .replace(mounted, "busybox@sha256:" + "b" * 64))
    for flag in ("--lock-image-digests", "--resolve-image-digests"):
        doc = json.loads(subprocess.check_output([*base, "config", flag, "--format=json"],
                                                 cwd=home, env=env, timeout=4))
        for mount in doc["services"]["web"]["volumes"]:
            assert mount["source"] == "docker.io/library/busybox@sha256:" + "b" * 64, mount
    print("Compose image mount preparation, identity, lock and subpaths passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, socket.socket(socket.AF_UNIX) as listener:
        listener.bind(tmp + "/sock")
        listener.listen()
        listener.settimeout(5)
        exercise(Path(sys.argv[1]).resolve(), Path(tmp), listener)
