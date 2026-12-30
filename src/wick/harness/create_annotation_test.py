"""Verify create and run annotation wire parity on a disposable socket or managed engine."""
import argparse
import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import tempfile
import threading

FLAGS = ("--annotation", "org.example=first", "--annotation=org.example=a=b",
         "--annotation", "bare", "--annotation=empty=", "--annotation", "comma=a,b",
         "--annotation", "unicode=é", "--label", "org.example=label")
EXPECTED = {"org.example": "a=b", "bare": "", "empty": "", "comma": "a,b", "unicode": "é"}
GUEST = ("alpine", "echo", "--annotation=guest")
CONTAINER_ID = "a" * 64


def socket_fixture(wick, home):
    requests = []
    starts = []

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def reply(self, code, payload):
            data = json.dumps(payload).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("API-Version", "1.52")
            self.send_header("Connection", "close")
            self.send_header("Ostype", "linux")
            self.end_headers()
            self.wfile.write(data)

        def do_HEAD(self):
            self.send_response(200)
            self.send_header("API-Version", "1.52")
            self.send_header("Connection", "close")
            self.send_header("Ostype", "linux")
            self.end_headers()

        def do_POST(self):
            if self.path.endswith(f"/containers/{CONTAINER_ID}/wait?condition=next-exit"):
                self.reply(200, {"StatusCode": 0})
                return
            if self.path.endswith(f"/containers/{CONTAINER_ID}/start"):
                starts.append(self.path)
                self.send_response(204)
                self.send_header("Connection", "close")
                self.end_headers()
                return
            assert self.path.endswith("/containers/create"), self.path
            requests.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
            self.reply(201, {"Id": CONTAINER_ID, "Warnings": []})

        def log_message(self, *_):
            pass

    socket_path = str(home / "sock")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{socket_path}")
    with socketserver.UnixStreamServer(socket_path, Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for client in (wick, "docker"):
                for command in (("container", "create"), ("create",),
                                ("container", "run", "-d"), ("run", "-d")):
                    before = (len(requests), len(starts))
                    result = subprocess.run([client, *command, "--pull=never", *FLAGS, *GUEST],
                                            env=env, capture_output=True, text=True, timeout=10)
                    assert result.returncode == 0, result
                    assert result.stdout.strip() == CONTAINER_ID, result
                    assert len(requests) == before[0] + 1
                    assert len(starts) == before[1] + int("run" in command)
                    body = requests[-1]
                    assert body["HostConfig"]["Annotations"] == EXPECTED, body
                    assert body["Labels"] == {"org.example": "label"}, body
                    assert body["Cmd"] == list(GUEST[1:]), body
            before = (len(requests), len(starts))
            for command in (("create",), ("container", "run"), ("run",)):
                for flags in (("--annotation", "large=" + "x" * 4096, "alpine"),
                              ("--annotation",)):
                    result = subprocess.run([wick, *command, *flags], env=env,
                                            capture_output=True, timeout=10)
                    assert result.returncode != 0 and (len(requests), len(starts)) == before, result
        finally:
            server.shutdown()
            thread.join()
    print("Verified native and stock Docker create and detached run annotation wire parity")


def live_engine(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args, client=(wick,)):
        return subprocess.check_output([*client, *args], cwd=home, env=env, text=True,
                                       timeout=120).strip()

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        for client in ((wick,), docker):
            container = run("container", "create", *FLAGS, *GUEST, client=client)
            for state in ("created", "exited"):
                info = json.loads(run("inspect", container, client=client))[0]
                assert info["State"]["Status"] == state, info
                assert info["HostConfig"]["Annotations"] == EXPECTED, info
                assert info["Config"]["Labels"] == {"org.example": "label"}, info
                if state == "created":
                    run("start", container, client=client)
                    assert run("wait", container, client=client) == "0"
            assert run("logs", container, client=client) == "--annotation=guest"
            run("rm", container, client=client)
            container = run("container", "run", "-d", *FLAGS, *GUEST, client=client)
            assert run("wait", container, client=client) == "0"
            info = json.loads(run("inspect", container, client=client))[0]
            assert info["State"]["Status"] == "exited", info
            assert info["HostConfig"]["Annotations"] == EXPECTED, info
            assert info["Config"]["Labels"] == {"org.example": "label"}, info
            assert run("logs", container, client=client) == "--annotation=guest"
            run("rm", container, client=client)
            assert run("run", "--rm", *FLAGS, *GUEST, client=client) == "--annotation=guest"
            assert not run("ps", "-aq", client=client)
            plain = run("create", "alpine", "true", client=client)
            info = json.loads(run("inspect", plain, client=client))[0]
            assert not info["HostConfig"].get("Annotations"), info
            run("rm", plain, client=client)
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified disposable engine annotation lifecycle")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=Path)
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise = live_engine if args.live else socket_fixture
        exercise(args.wick.resolve(), Path(directory))
