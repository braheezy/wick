"""Exercise multi-target container lifecycle against a socket and a disposable VM."""
import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlsplit

from image_fixture import seed

wick = Path(sys.argv[1]).resolve()


def invoke(binary, env, *args, fail=False):
    result = subprocess.run([binary, *args], env=env, capture_output=True,
                            text=True, timeout=45)
    assert (result.returncode != 0) == fail, (args, result)
    return result


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body=b""):
        self.send_response(status)
        self.send_header("API-Version", "1.52")
        self.send_header("Ostype", "linux")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/json")
        self.send_header("Connection", "close")
        self.end_headers()
        if body:
            try:
                self.wfile.write(body)
            except BrokenPipeError:
                # Wick can reject a failed HTTP status before reading its body.
                assert status >= 400

    def do_HEAD(self):
        self.reply(200)

    def do_POST(self):
        target, command = urlsplit(self.path).path.split("/containers/", 1)[1].split("/")
        self.server.requests.append((target, command))
        if target == "absent":
            self.reply(404, b'{"message":"No such container: absent"}')
        elif target == "conflict":
            self.reply(409, b'{"message":"lifecycle conflict"}')
        elif command == "wait" and target == "malformed":
            self.reply(200, b'{"StatusCode":"invalid"}')
        elif command == "wait":
            code = 9 if target == "one" else 23
            self.reply(200, json.dumps({"StatusCode": code}).encode())
        else:
            self.reply(204)

    def do_DELETE(self):
        target = urlsplit(self.path).path.split("/containers/", 1)[1]
        self.server.requests.append((target, "rm"))
        if target == "absent":
            self.reply(404, b'{"message":"No such container: absent"}')
        elif target == "conflict":
            self.reply(409, b'{"message":"container conflict is running"}')
        else:
            self.reply(204)

    def log_message(self, *_):
        pass


def offline(home):
    sock = str(home / "sock")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST="unix://" + sock,
               DOCKER_API_VERSION="1.52")
    with socketserver.ThreadingUnixStreamServer(sock, Handler) as server:
        server.requests = []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for binary in (wick, "docker"):
                for command in ("start", "stop", "restart", "kill", "pause", "unpause", "rm", "wait"):
                    for prefix in ((), ("container",)):
                        names = ("absent", "one", "conflict", "two")
                        before = len(server.requests)
                        result = invoke(binary, env, *prefix, command, *names, fail=True)
                        expected = ["9", "23"] if command == "wait" else ["one", "two"]
                        assert result.stdout.splitlines() == expected, result
                        assert "absent" in result.stderr and "conflict" in result.stderr, result
                        actual = server.requests[before:]
                        requests = [(name, command) for name in names]
                        assert sorted(actual) == sorted(requests), actual
                        if command in ("wait", "start"):
                            assert actual == requests, actual
                result = invoke(binary, env, "container", "remove", "-f", "absent", "/one/")
                assert result.stdout.splitlines() == ["/one/"], result
                result = invoke(binary, env, "rm", "-f", "absent", "conflict", "two", fail=True)
                assert result.stdout.splitlines() == ["two"], result
                assert "conflict" in result.stderr, result
                result = invoke(binary, env, "wait", "malformed", "one", fail=True)
                assert result.stdout.splitlines() == ["9"], result
            # Invalid native path components never become engine requests,
            # and an independent valid target can still be processed.
            before = len(server.requests)
            result = invoke(wick, env, "stop", "bad?query", "one", fail=True)
            assert result.stdout.splitlines() == ["one"], result
            assert server.requests[before:] == [("one", "stop")]
        finally:
            server.shutdown()
            thread.join()
    print("Verified offline multi-target lifecycle routing, errors and wait order")


def live(home, program):
    state = home / ".wick"
    store = state / "store"
    state.mkdir(mode=0o700)
    store.mkdir(mode=0o700)
    seed(store, program)
    (state / "settings.json").write_text(json.dumps({
        "cpus": 2, "memory_gib": 2, "root_disk_gib": 1,
        "volume_disk_gib": 1, "idle_seconds": 0,
    }))
    env = dict(HOME=str(home), PATH=os.environ["PATH"])
    docker_env = dict(env, DOCKER_HOST=f"unix://{state / 'docker.sock'}", DOCKER_API_VERSION="1.52")
    try:
        invoke(wick, env, "engine", "start")
        for binary, client_env in ((wick, env), ("docker", docker_env)):
            def cli(*args, fail=False):
                return invoke(binary, client_env, *args, fail=fail).stdout.splitlines()

            def inspect(name):
                return json.loads("\n".join(cli("inspect", name)))[0]["State"]

            def ready(name):
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if "ready" in cli("logs", name):
                        return
                    time.sleep(.05)
                raise AssertionError(inspect(name))

            for name in ("one", "two"):
                cli("create", "--name", name, "wick-test", "stop-timeout")
            assert cli("wait", "one", "absent", "two", fail=True) == ["0", "0"]
            assert cli("container", "start", "absent", "one", "two", fail=True) == ["one", "two"]
            ready("one")
            ready("two")
            assert cli("rm", "one", "absent", fail=True) == []
            assert cli("pause", "absent", "one", "two", fail=True) == ["one", "two"]
            assert all(inspect(name)["Paused"] for name in ("one", "two"))
            assert cli("container", "unpause", "one", "absent", "two", fail=True) == ["one", "two"]
            assert not any(inspect(name)["Paused"] for name in ("one", "two"))
            # Cancel an active waiter and ensure another can reuse its slot.
            with subprocess.Popen([binary, "wait", "one"], env=client_env,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as cancelled:
                time.sleep(.1)
                assert cancelled.poll() is None
                cancelled.kill()
                cancelled.wait(timeout=5)
            # Wait on the first target even when the second exits earlier.
            with subprocess.Popen([binary, "container", "wait", "one", "absent", "two"],
                                  env=client_env, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as waiter:
                try:
                    time.sleep(.1)
                    cli("kill", "two", "absent", fail=True)
                    assert waiter.poll() is None
                    assert cli("stop", "--signal", "USR1", "absent", "one", fail=True) == ["one"]
                    output, errors = waiter.communicate(timeout=10)
                    assert waiter.returncode != 0 and output.splitlines() == ["0", "137"], (output, errors)
                finally:
                    if waiter.poll() is None:
                        waiter.kill()
            assert cli("container", "restart", "--timeout", "0", "one", "absent", "two", fail=True) == ["one", "two"]
            ready("one")
            ready("two")
            assert cli("stop", "--timeout", "0", "absent", "one", "two", fail=True) == ["one", "two"]
            assert cli("wait", "two", "one") == ["137", "137"]
            assert cli("rm", "absent", "one", fail=True) == ["one"]
            assert cli("rm", "-f", "absent", "two") == ["two"]
            assert not cli("ps", "-aq")
        # Shutdown releases an active wait even without a container exit
        # arriving through the normal command completion path.
        invoke(wick, env, "run", "-d", "--name", "shutdown", "wick-test", "stop-timeout")
        with subprocess.Popen([wick, "wait", "shutdown"], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as waiter:
            try:
                time.sleep(.1)
                assert waiter.poll() is None
                invoke(wick, env, "engine", "stop")
                waiter.communicate(timeout=10)
            finally:
                if waiter.poll() is None:
                    waiter.kill()
    finally:
        invoke(wick, env, "engine", "stop")
    print("Verified managed multi-target lifecycle transitions, wait order and cleanup")


with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
    offline(Path(directory))
if len(sys.argv) > 2:
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        live(Path(directory), Path(sys.argv[2]).resolve())
