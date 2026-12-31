"""Compose 5.8.1 create-only startup and attach dry-run on a disposable socket."""
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import IDENTITY, IMAGE, reply, request, snapshot


def exercise(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    (home / "compose.yaml").write_text(f"services: {{web: {{image: {IMAGE}}}}}\n")
    state = snapshot()
    record = state["containers"].pop()

    def invoke(*args, create=False, start=False, error=None):
        command = [binary, "compose", "-p", "demo", "--progress=plain", *args]
        with subprocess.Popen(command, env=env, cwd=home, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
                data = dict(state, images=[]) if "attach" in args else state
                reply(conn, "200 OK", json.dumps(data).encode())
                if create:
                    conn, body = request(listener, "POST", "/v1.52/containers/create?name=demo-web-1")
                    record.update(owner=json.loads(body)["WickCompose"], state="created")
                    state["containers"].append(record)
                    reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
                if start:
                    conn, _ = request(listener, "POST", f"/v1.52/containers/{IDENTITY}/start")
                    reply(conn, "204 No Content")
                    record["state"] = "running"
                out, err = proc.communicate(timeout=5)
                assert not select.select([listener], [], [], 0)[0], args
                if error:
                    assert proc.returncode != 0 and error in err, (args, out, err)
                else:
                    assert proc.returncode == 0, (args, out, err)
                return out
            finally:
                if proc.poll() is None:
                    proc.kill()

    assert invoke("up", "--dry-run", "--no-start", "-y") == b"create web\n"
    invoke("up", "--no-start", "--yes", "--wait", create=True)
    invoke("up", "--yes=false", "--no-start")
    assert invoke("up", "--dry-run", "--no-start=false") == b"start web\n"
    invoke("start", start=True)
    invoke("up", "-y", "--no-start")
    for args in (("--dry-run", "attach", "web"), ("attach", "web", "--dry-run", "--no-stdin")):
        invoke(*args, error=b"dry-run mode")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        home = Path(directory)
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), home, listener)
    print("Compose create-only, start and dry-run attachment passed")
