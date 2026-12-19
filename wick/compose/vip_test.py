"""Exercise both TCP listeners and readiness on a disposable Wick pool."""
import argparse
from contextlib import ExitStack
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time


def exercise(args, root):
    project = "vip" + secrets.token_hex(4)
    file = root / "compose.yaml"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("COMPOSE_", "DOCKER_CONTEXT"))}
    env["DOCKER_HOST"] = "unix://" + args.socket
    client = [args.wick, "compose", "-p", project, "-f", str(file)]
    one, two, reader = (project + suffix for suffix in ("-api-1", "-api-2", "-reader-1"))

    def call(*command, fail=False):
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=30)
        if bool(result.returncode) != fail:
            raise AssertionError((command, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def ready(container, enable):
        cmd = "rm -f /tmp/ready"
        expected = "unhealthy"
        if enable:
            cmd = f"echo {container} >/tmp/www/index.html; touch /tmp/ready"
            expected = "healthy"
        call("docker", "exec", container, "sh", "-ec", cmd)
        for _ in range(60):
            state = json.loads(call("docker", "inspect", container))[0]["State"]
            if state["Health"]["Status"] == expected:
                return
            time.sleep(.1)
        raise AssertionError(state)

    def connect(path="/"):
        sock = socket.create_connection(address, timeout=5)
        sock.sendall(f"GET {path} HTTP/1.0\r\n".encode())
        return sock

    def finish(sock):
        sock.sendall(b"\r\n")
        with http.client.HTTPResponse(sock) as response:
            response.begin()
            assert response.status == 200
            return response.read()

    def get():
        with connect() as sock:
            return finish(sock).decode().strip()

    def refused():
        try:
            get()
        except (ConnectionError, http.client.RemoteDisconnected):
            return
        raise AssertionError("unexpected admission")

    def internal():
        lookup = call("docker", "exec", reader, "nslookup", "-type=A", "api")
        assert "10.74.3.254" in lookup, lookup
        return call("docker", "exec", reader, "wget", "-qO-", "http://api:8080/").strip()

    api = dict(image="busybox", deploy=dict(replicas=2, endpoint_mode="vip"),
               command=["sh", "-ec", "mkdir -p /tmp/www; trap 'exit 0' TERM; "
                         "busybox httpd -f -p 8080 -h /tmp/www & wait"],
               healthcheck=dict(test="test -e /tmp/ready && wget -qO- http://127.0.0.1:8080/ >/dev/null",
                                interval="100ms", retries=1))
    config = dict(services=dict(api=api, reader=dict(image="busybox", command="sleep 300")))
    try:
        with socket.socket() as reserved:
            reserved.bind(("127.0.0.1", 0))
            reserved.listen()
            address = reserved.getsockname()
            api["ports"] = [f"127.0.0.1:{address[1]}:8080"]
            file.write_text(json.dumps(config))
            call(*client, "up", "-d", fail=True)
            call(*client, "down", "-t", "0")
        call(*client, "up", "-d")
        time.sleep(.3)
        refused()
        ready(one, True)
        assert get() == internal() == one
        ready(two, True)
        assert {get() for _ in range(8)} == {one, two}
        assert {internal(), internal()} == {one, two}
        with connect() as half:
            half.sendall(b"\r\n")
            half.shutdown(socket.SHUT_WR)
            with http.client.HTTPResponse(half) as response:
                response.begin()
                assert response.read().decode().strip() in (one, two)
        call("docker", "pause", two)
        assert get() == get() == one
        call("docker", "unpause", two)
        for backend in (one, two):
            call("docker", "exec", backend, "dd", "if=/dev/zero", "of=/tmp/www/big", "bs=1M", "count=4")
        with ExitStack() as connections:
            # Wait for response headers on every flow. A Mac connect can
            # complete before libslirp delivers its SYN to the guest.
            held = []
            for _ in range(64):
                sock = connections.enter_context(connect("/big"))
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
                sock.sendall(b"\r\n")
                response = connections.enter_context(http.client.HTTPResponse(sock))
                response.begin()
                assert response.status == 200
                held.append(response)
            refused()
            for response in held:
                assert response.read(1024) == bytes(1024)
        with connect("/big") as slow:
            slow.sendall(b"\r\n")
            time.sleep(.15)
            assert get() in (one, two)
            with http.client.HTTPResponse(slow) as response:
                response.begin()
                assert response.read() == bytes(4 << 20)
        ready(one, False)
        assert get() == internal() == two
        with connect() as held:
            time.sleep(.1)
            ready(one, True)
            with subprocess.Popen([*client, "up", "-d", "--scale", "api=1", "-t", "6"], env=env) as scale:
                time.sleep(.4)
                assert scale.poll() is None
                assert get() == get() == one
                assert finish(held).decode().strip() == two
                held.close()
                assert scale.wait(timeout=8) == 0
        assert internal() == get() == one
        call(*client, "up", "-d")
        time.sleep(.3)
        ready(two, True)
        ready(one, False)
        with connect():
            time.sleep(.1)
            before = time.monotonic()
            call("docker", "stop", "-t", "2", two)
            assert .8 <= time.monotonic() - before < 4
        refused()
        call(*client, "up", "-d")
        time.sleep(.3)
        ready(two, True)
        ready(one, True)
        assert {get(), get()} == {one, two}
        call("docker", "rm", "-f", one)
        assert internal() == get() == two
        call(*client, "down", "-t", "0")
        del api["ports"]
        api["expose"] = ["8080"]
        file.write_text(json.dumps(config))
        call(*client, "up", "-d")
        time.sleep(.3)
        ready(one, True)
        assert internal() == one
        print("Compose VIP readiness, pause, 64-flow limit, half-close, slow reader, drain, deadline, loss and reuse passed")
    finally:
        call(*client, "down", "-t", "0")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("socket")
    parser.add_argument("--wick", required=True)
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
