"""Verify create attachment stream parity on a disposable socket or managed engine."""
import argparse
import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import tempfile
import threading

# stdin, stdout, stderr, OpenStdin and StdinOnce in the create request.
FIELDS = ("AttachStdin", "AttachStdout", "AttachStderr", "OpenStdin", "StdinOnce")
CASES = (
    ((), (False, True, True, False, False)),
    (("-i",), (True, True, True, True, True)),
    (("--attach", "stdout"), (False, True, False, False, False)),
    (("-aSTDERR",), (False, False, True, False, False)),
    (("--attach=stdin",), (True, False, False, False, False)),
    (("-a", "stdout", "--attach=stderr", "-astdout"), (False, True, True, False, False)),
    (("-ia", "StDeRr"), (True, False, True, True, True)),
    (("-a=stdin", "-a", "stderr"), (True, False, True, False, False)),
)
GUEST = ("alpine", "echo", "--attach=guest")
CONTAINER_ID = "a" * 64


def socket_fixture(wick, home):
    requests = []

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
                for command in (("container", "create"), ("create",)):
                    for flags, expected in CASES:
                        before = len(requests)
                        result = subprocess.run([client, *command, "--pull=never", *flags, *GUEST],
                                                env=env, capture_output=True, text=True, timeout=10)
                        assert result.returncode == 0, result
                        assert result.stdout.strip() == CONTAINER_ID, result
                        assert len(requests) == before + 1, requests
                        body = requests[-1]
                        assert tuple(body.get(field, False) for field in FIELDS) == expected, body
                        assert body["Cmd"] == list(GUEST[1:]), body
                    for flags, tty in ((("-t",), True), (("--tty",), True),
                                       (("--tty=false",), False), (("-t=false",), False),
                                       (("-t", "--tty=false"), False),
                                       (("--tty=false", "-t"), True)):
                        before = len(requests)
                        result = subprocess.run([client, *command, "--pull=never", *flags,
                                                 "-i=false", *GUEST], env=env,
                                                capture_output=True, text=True, timeout=10)
                        assert result.returncode == 0, result
                        assert len(requests) == before + 1
                        assert requests[-1]["Tty"] is tty, requests[-1]
                        assert not requests[-1]["OpenStdin"]
                    result = subprocess.run([client, *command, "--pull=never", "-it", *GUEST],
                                            env=env, capture_output=True, text=True, timeout=10)
                    assert result.returncode == 0, result
                    assert requests[-1]["Tty"] and requests[-1]["OpenStdin"], requests[-1]
                    for flags in (("--attach=",), ("-a", "invalid"), ("-a", "stdout,stderr"),
                                  ("-a", " stdout"), ("-a", "stdout", "-a", "bad")):
                        before = len(requests)
                        result = subprocess.run([client, *command, *flags, "alpine"],
                                                env=env, capture_output=True, timeout=10)
                        assert result.returncode != 0 and not result.stdout, result
                        assert len(requests) == before, requests
            before = len(requests)
            for command in (("create", "--attach"), ("run", "--attach")):
                result = subprocess.run([wick, *command], env=env, capture_output=True, timeout=10)
                assert result.returncode != 0 and len(requests) == before, result
        finally:
            server.shutdown()
            thread.join()
    print("Verified native and stock Docker create attachment wire parity")


def live_engine(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args, client=(wick,)):
        return subprocess.check_output([*client, *args], cwd=home, env=env, text=True,
                                       timeout=120).strip()

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        for client in ((wick,), docker):
            for flags, expected in CASES:
                container = run("container", "create", *flags, *GUEST, client=client)
                for state in ("created", "exited"):
                    info = json.loads(run("inspect", container, client=client))[0]
                    assert info["State"]["Status"] == state, info
                    assert tuple(info["Config"][field] for field in FIELDS[:4]) == expected[:4], info
                    if state == "created":
                        run("start", container, client=client)
                        assert run("wait", container, client=client) == "0"
                assert run("logs", container, client=client) == "--attach=guest"
                run("rm", container, client=client)
            # AttachStdin alone must not leave the guest waiting for input.
            container = run("create", "-a", "stdin", "alpine", "cat", client=client)
            run("start", container, client=client)
            assert run("wait", container, client=client) == "0"
            run("rm", container, client=client)
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified disposable engine attachment configuration lifecycle")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=Path)
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise = live_engine if args.live else socket_fixture
        exercise(args.wick.resolve(), Path(directory))
