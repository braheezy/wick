"""Verify Compose ps dry-run against a disposable read-only engine socket."""
import json
import select
import socket
import subprocess
import sys
import tempfile
from pathlib import Path


def list_containers(wick, root, listener, snapshot, args):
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
                assert request.split(b"\r\n", 1)[0] == b"GET /v1.52/wick/compose/v1 HTTP/1.1", request
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + snapshot)
            stdout, stderr = proc.communicate(timeout=5)
            assert proc.returncode == 0 and not stderr, (args, stdout, stderr)
            assert not select.select([listener], [], [], 0)[0], args
            return stdout
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def exercise(wick, root, listener):
    containers = []
    for service, state, identity in (("app", "running", "a"), ("db", "exited", "b")):
        containers.append(dict(id=identity * 64, name=f"demo-{service}-1", state=state,
                               owner=dict(project="demo", service=service, number=1, hash="c" * 64),
                               digest=None, private=False, published=False, bound=False))
    snapshot = json.dumps(dict(capacity=32, containers=containers, images=[], volumes=False,
                               publish=False, export_path=None, writable=False)).encode()
    cases = [([], b"demo-app-1"), (["-aq"], b"b" * 64),
             (["app", "--format=json"], b'"Service":"app"'),
             (["--filter=status=exited", "--services"], b"db\n")]
    for flags, marker in cases:
        expected = list_containers(wick, root, listener, snapshot, ["ps", *flags])
        assert marker in expected, expected
        for args in (["--dry-run", "ps", *flags], ["ps", "--dry-run", *flags],
                     ["ps", *flags, "--dry-run=true"], ["ps", *flags, "--dry-run=false"],
                     ["--dry-run=false", "ps", *flags]):
            assert list_containers(wick, root, listener, snapshot, args) == expected, args

    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    for args in (["ps", "--dry-run=invalid"], ["--dry-run", "exec", "app", "true"],
                 ["ps", "--dry-run", "--filter=name=app"]):
        result = subprocess.run([wick, "compose", *args], cwd=root, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode == 1 and not result.stdout, result
        assert not select.select([listener], [], [], 0)[0], args


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        root = Path(directory)
        (root / "compose.yaml").write_text("services: {app: {image: alpine}, db: {image: alpine}}\n")
        listener.bind(str(root / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), root, listener)
    print("Compose ps dry-run matches normal inspection without mutations")
