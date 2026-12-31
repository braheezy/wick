"""Check Compose pushes against an isolated Engine socket without publishing."""
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import reply, request


def exercise(binary, home, listener):
    env = dict(HOME=str(home), DOCKER_CONFIG=str(home), PATH=os.environ["PATH"],
               DOCKER_HOST=f"unix://{home}/sock")
    (home / "compose.yaml").write_text("""
services:
  app:
    image: org/app
    build: {context: ., tags: [org/app:dev, org/app:latest]}
    depends_on: [db]
  db: {image: org/db, build: .}
  remote: {image: alpine}
  local: {build: .}
""")

    def invoke(*args, responses=(), fail=False):
        with subprocess.Popen([binary, "compose", "-p", "demo", "push", *args], cwd=home,
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                for route, status, body in responses:
                    conn, data = request(listener, "POST", "/v1.52/images/org/" + route)
                    assert data == b""
                    reply(conn, status, body)
                stdout, stderr = proc.communicate(timeout=5)
                assert bool(proc.returncode) == fail, (args, stdout, stderr)
                return stdout
            finally:
                if proc.poll() is None:
                    proc.kill()

    assert invoke("--dry-run", "app").splitlines() == [
        b"Would push org/app:latest", b"Would push org/app:dev"]
    assert not invoke("--dry-run", "remote", "local")
    routes = ["app/push?tag=latest", "app/push?tag=dev", "db/push?tag=latest"]
    ok = [(route, "200 OK", b'{"status":"Pushed"}\n') for route in routes]
    assert not invoke("-q", "--include-deps", "app", responses=ok)
    missing = [(routes[-1], "404 Not Found", b'{}')]
    assert not invoke("--ignore-missing", "db", responses=missing)
    invoke("--ignore-missing=false", "db", responses=missing, fail=True)
    denied = [(routes[-1], "200 OK", b'{"status":"Preparing"}\n{"error":"denied"}\n')]
    invoke("--ignore-missing", "db", responses=denied, fail=True)
    invoke("--ignore-push-failures", "db", responses=denied)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        home = Path(directory)
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), home, listener)
