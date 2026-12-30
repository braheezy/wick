"""Verify one-off previews against a disposable snapshot-only engine socket."""
import json
import select
import socket
import subprocess
import sys
import tempfile
from pathlib import Path


def preview(wick, root, listener, args, images, cached=False, containers=()):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    with subprocess.Popen([wick, "compose", "-p", "demo", *args], cwd=root,
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            with listener.accept()[0] as conn:
                conn.settimeout(5)
                request = b""
                while b"\r\n\r\n" not in request:
                    packet = conn.recv(4096)
                    assert packet and len(request) < 8192
                    request += packet
                line = request.split(b"\r\n", 1)[0]
                prefix = b"GET /v1.52/wick/compose/v1?images="
                assert line.startswith(prefix) and line.endswith(b" HTTP/1.1"), line
                names = line[len(prefix):-len(b" HTTP/1.1")].decode().split(",")
                assert sorted(names) == sorted(images), (args, names)
                digest = "sha256:" + "a" * 64 if cached else None
                snapshot = dict(capacity=32, containers=containers, volumes=True, publish=True,
                                export_path=None, writable=False,
                                images=[dict(name=name, digest=digest) for name in names])
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" +
                             json.dumps(snapshot).encode())
            stdout, stderr = proc.communicate(timeout=5)
            assert proc.returncode == 0 and not stderr, (args, stdout, stderr)
            assert not select.select([listener], [], [], 0)[0], args
            return stdout.decode().splitlines()
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def exercise(wick, root, listener):
    expected = ["create db", "start db", "create app", "start app"]
    for args in (["run", "--dry-run"], ["--dry-run", "run"],
                 ["run", "--dry-run=true", "--rm"], ["run", "--dry-run", "-d"],
                 ["--dry-run=false", "run", "--dry-run"],
                 ["run", "--dry-run", "--interactive=false"],
                 ["run", "--dry-run", "--quiet"]):
        assert preview(wick, root, listener, [*args, "app", "echo", "--dry-run=false"],
                       ["alpine", "busybox"], cached=True) == expected
    assert preview(wick, root, listener, ["run", "--dry-run", "--no-deps", "app"],
                   ["alpine"]) == ["pull app", "create app", "start app"]
    assert preview(wick, root, listener, ["run", "--dry-run", "--no-deps", "--pull=always", "app"],
                   ["alpine"], cached=True) == ["pull alpine", "replan after pull"]
    assert preview(wick, root, listener, ["run", "--dry-run", "--build", "builder"],
                   ["demo-builder"]) == ["build builder", "replan after build"]

    running = [dict(id=identity * 64, name=f"demo-{service}-1", state="running",
                    owner=dict(project="demo", service=service, number=1, hash="c" * 64),
                    digest="sha256:" + "a" * 64, private=False, published=False, bound=False)
               for service, identity in (("app", "a"), ("db", "b"))]
    assert preview(wick, root, listener,
                   ["run", "--dry-run", "--no-recreate", "-e", "TOKEN=fixture-secret", "app"],
                   ["alpine", "busybox"], cached=True,
                   containers=running) == ["keep db", "create app", "start app"]

    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    for args in (["run", "--dry-run=invalid", "app"], ["run", "--dry-run"],
                 ["--dry-run", "run", "--dry-run=false", "app"],
                 ["run", "app", "--dry-run"], ["run", "--dry-run", "unknown"]):
        result = subprocess.run([wick, "compose", *args], cwd=root, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode == 1 and not result.stdout, (args, result)
        assert not select.select([listener], [], [], 0)[0], args


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        root = Path(directory)
        (root / "compose.yaml").write_text("""services:
  app: {image: alpine, depends_on: [db], scale: 3}
  db: {image: busybox}
  builder: {build: .}
""")
        (root / "Dockerfile").write_text("FROM alpine\n")
        listener.bind(str(root / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), root, listener)
    print("Compose run previews one-off startup and image preparation without mutations")
