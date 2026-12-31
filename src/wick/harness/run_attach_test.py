"""Verify run attachment selection against Docker CLI 29.10.2."""
import argparse
import http.server
import json
import os
from pathlib import Path
import socketserver
import struct
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit

from create_attach_test import CASES, CONTAINER_ID, FIELDS

COMMAND = ("alpine", "sh", "-c", "echo output; echo error >&2; exit 17", "--attach=guest")


def socket_fixture(wick, home):
    requests = []
    started = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def reply(self, code, payload=b""):
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("API-Version", "1.52")
            self.send_header("Ostype", "linux")
            self.send_header("Connection", "close")
            self.end_headers()
            if payload:
                self.wfile.write(payload)

        def do_HEAD(self):
            self.reply(200)

        def do_POST(self):
            route = urlsplit(self.path)
            action = route.path.rsplit("/", 1)[-1]
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            if action == "create":
                requests.append((action, json.loads(body)))
                self.reply(201, json.dumps({"Id": CONTAINER_ID, "Warnings": []}).encode())
            elif action == "attach":
                selected = parse_qs(route.query)
                requests.append((action, selected))
                self.send_response(101)
                self.send_header("Connection", "Upgrade")
                self.send_header("Upgrade", "tcp")
                tty = requests[0][1].get("Tty", False)
                self.send_header("Content-Type", "application/vnd.docker.raw-stream" if tty else
                                 "application/vnd.docker.multiplexed-stream")
                self.end_headers()
                self.close_connection = True
                assert started.wait(8)
                if selected.get("stdin") == ["1"]:
                    self.connection.settimeout(8)
                    assert self.connection.recv(1) == b""
                for stream, label, data in ((1, "stdout", b"output\n"), (2, "stderr", b"error\n")):
                    if selected.get(label) == ["1"]:
                        self.wfile.write(data if tty else struct.pack(">B3xI", stream, len(data)) + data)
            elif action == "wait":
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                assert started.wait(8)
                self.wfile.write(b'{"StatusCode":17}')
            elif action == "resize":
                self.reply(200)
            elif action == "start":
                started.set()
                self.reply(204)
            else:
                raise AssertionError(self.path)

        def log_message(self, *_):
            pass

    socket_path = str(home / "sock")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{socket_path}")
    with socketserver.ThreadingUnixStreamServer(socket_path, Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for client in (wick, "docker"):
                for command in (("container", "run"), ("run",)):
                    for flags, expected in (*CASES, (("-d", "--detach=false", "-a", "stderr"),
                                                     (False, False, True, False, False))):
                        requests.clear()
                        started.clear()
                        result = subprocess.run([client, *command, "--pull=never", *flags, *COMMAND],
                                                env=env, input="", capture_output=True, text=True,
                                                timeout=15)
                        assert result.returncode == 17, result
                        assert result.stdout == ("output\n" if expected[1] else ""), result
                        assert result.stderr == ("error\n" if expected[2] else ""), result
                        assert len(requests) == 2, requests
                        body = requests[0][1]
                        assert tuple(body.get(field, False) for field in FIELDS) == expected, body
                        assert body["Cmd"] == list(COMMAND[1:]), body
                        query = requests[1][1]
                        assert query.get("stream") == ["1"], query
                        assert tuple(query.get(key) == ["1"] for key in
                                     ("stdin", "stdout", "stderr")) == expected[:3], query
                    for flags, tty in ((("-t",), True), (("--tty",), True),
                                       (("-t=false",), False), (("--tty=false",), False),
                                       (("-t", "--tty=false"), False),
                                       (("--tty=false", "-t"), True)):
                        requests.clear()
                        started.clear()
                        result = subprocess.run([client, *command, "--pull=never", *flags,
                                                 "-i=false", *COMMAND], env=env,
                                                capture_output=True, text=True, timeout=15)
                        assert result.returncode == 17, result
                        assert len(requests) == 2, requests
                        assert requests[0][1]["Tty"] is tty
                        assert not requests[0][1]["OpenStdin"]
                        assert result.stdout == ("output\nerror\n" if tty else "output\n"), result
                        assert result.stderr == ("" if tty else "error\n"), result
                    for flags, tty in ((("-dit",), True), (("-di", "--tty"), True),
                                       (("-dit", "--tty=false"), False)):
                        requests.clear()
                        started.clear()
                        result = subprocess.run([client, *command, "--pull=never", *flags,
                                                 *COMMAND], env=env, input="",
                                                capture_output=True, text=True, timeout=10)
                        assert result.returncode == 0 and result.stdout.strip() == CONTAINER_ID, result
                        assert len(requests) == 1, requests
                        body = requests[0][1]
                        assert body["Tty"] is tty and body["OpenStdin"], body
                        assert not any(body.get(field, False) for field in FIELDS[:3]), body
                    requests.clear()
                    result = subprocess.run([client, *command, "--pull=never", "-it", *COMMAND],
                                            env=env, input="", capture_output=True, timeout=10)
                    assert result.returncode != 0 and not requests, result
                    for flags in (("-a", "bad"), ("--attach=",), ("-a", "stdout,stderr"),
                                  ("-d", "-a", "stdout"), ("-a", "stdin", "-d")):
                        requests.clear()
                        result = subprocess.run([client, *command, *flags, "alpine"], env=env,
                                                capture_output=True, timeout=10)
                        assert result.returncode != 0 and not requests, result
        finally:
            server.shutdown()
            thread.join()
    print("Verified native and stock Docker run attachment wire parity")


def live_engine(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args, client=(wick,), code=0, data=""):
        result = subprocess.run([*client, *args], cwd=home, env=env, text=True, input=data,
                                capture_output=True, timeout=120)
        assert result.returncode == code, result
        return result.stdout.strip(), result.stderr.strip()

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket")[0])
        for client in ((wick,), docker):
            for flags, expected in CASES:
                stdout, stderr = run("container", "run", "--name", "selected", *flags, *COMMAND,
                                     client=client, code=17)
                assert stdout == ("output" if expected[1] else ""), (flags, stdout)
                assert stderr == ("error" if expected[2] else ""), (flags, stderr)
                info = json.loads(run("inspect", "selected", client=client)[0])[0]
                assert info["State"]["ExitCode"] == 17, info
                assert tuple(info["Config"][key] for key in FIELDS[:4]) == expected[:4], info
                assert run("logs", "selected", client=client) == ("output", "error")
                run("rm", "selected", client=client)

            assert run("run", "--rm", "-i", "-a", "stdout", "alpine", "cat",
                       client=client, data="input\n") == ("input", "")
            assert run("run", "--rm", "-i", "-a", "stdin", "alpine", "sh", "-c",
                       'read -r line; [ "$line" = input ]', client=client, data="input\n") == ("", "")
            assert run("run", "--rm", "-a", "stdin", "alpine", "cat", client=client) == ("", "")
            assert run("run", "--rm", "-t", "-a", "stdout", "alpine", "sh", "-c",
                       "echo output; echo error >&2", client=client)[0].splitlines() == ["output", "error"]
            assert run("run", "--rm", "-t", "-a", "stderr", "alpine", "sh", "-c",
                       "echo output; echo error >&2; exit 19", client=client, code=19) == ("", "")
            assert not run("ps", "-aq", client=client)[0]
    finally:
        run("engine", "stop")
    print("Verified disposable engine run attachment lifecycle")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=Path)
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise = live_engine if args.live else socket_fixture
        exercise(args.wick.resolve(), Path(directory))
