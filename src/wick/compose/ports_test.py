"""Publish three local services and exercise independent listener lifetimes."""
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
    project = "ports" + secrets.token_hex(4)
    file = root / "compose.yaml"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("COMPOSE_", "DOCKER_CONTEXT"))}
    env["DOCKER_HOST"] = "unix://" + args.socket
    client = [args.wick, "compose", "-p", project, "-f", str(file)]

    def call(*command, fail=False):
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=30)
        if bool(result.returncode) != fail:
            raise AssertionError((command, result.returncode, result.stdout, result.stderr))
        return result.stderr if fail else result.stdout

    def name(service):
        return f"{project}-{service}-1"

    def inspect(service):
        return json.loads(call("docker", "inspect", name(service)))[0]

    def fetch(port, expected):
        for _ in range(10):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            try:
                conn.request("GET", "/")
                reply = conn.getresponse()
                body = reply.read().decode().strip()
                assert body == expected, (port, body, expected)
                return
            except (ConnectionError, socket.timeout):
                time.sleep(.05)
            finally:
                conn.close()
        raise AssertionError((port, expected))

    def closed(port):
        with socket.socket() as sock:
            sock.settimeout(1)
            assert sock.connect_ex(("127.0.0.1", port)) != 0, port

    def service(label, *ports):
        script = (f"mkdir -p /tmp/site; echo {label} >/tmp/site/index.html; "
                  "mkdir -p /tmp/admin; echo admin >/tmp/admin/index.html; "
                  "httpd -f -p 8081 -h /tmp/admin & exec httpd -f -p 8080 -h /tmp/site")
        return dict(image="busybox", ports=ports, command=["sh", "-ec", script])

    with ExitStack() as stack:
        ports = []
        for _ in range(6):
            sock = stack.enter_context(socket.socket())
            sock.bind(("127.0.0.1", 0))
            ports.append(sock.getsockname()[1])
    web, api, admin, alias, db, extra = ports
    services = dict(web=service("web", f"{web}:8080"),
                    api=service("api", f"127.0.0.1:{api}:8080/tcp", f"{admin}:8081", f"{alias}:8080"),
                    db=service("db", f"{db}:8080"))

    def save():
        file.write_text(json.dumps(dict(services=services)))

    save()
    try:
        call(*client, "up", "-d")
        for port, expected in zip(ports, ["web", "api", "admin", "api", "db"]):
            fetch(port, expected)
        assert call(*client, "up", "-d").count("keep ") == 3
        before = inspect("api")
        actual = before["NetworkSettings"]["Ports"]
        assert before["HostConfig"]["PortBindings"] == actual
        assert [int(b["HostPort"]) for b in actual["8080/tcp"]] == [api, alias]
        assert actual["8081/tcp"] == [dict(HostIp="0.0.0.0", HostPort=str(admin))]
        for reported in (call("docker", "ps"), call(*client, "ps")):
            for port in ports[:5]:
                address = "127.0.0.1" if port == api else "0.0.0.0"
                assert f"{address}:{port}->" in reported, reported
        for port, error in ((web, "publisher in use"), (extra, "already in use")):
            with socket.socket() as busy:
                if port == extra:
                    busy.bind(("127.0.0.1", extra))
                    busy.listen()
                services["api"] = service("changed", f"{port}:8080")
                save()
                message = call(*client, "up", "-d", fail=True)
                assert error in message, message
                if port == extra:
                    assert f"0.0.0.0:{extra}" in message and "services.api.ports" in message, message
                assert inspect("api")["Id"] == before["Id"]
                fetch(api, "api")
        with socket.create_connection(("127.0.0.1", web), timeout=5) as held:
            held.sendall(b"GET / HTTP/1.0\r\n")
            time.sleep(.15)
            call("docker", "restart", "-t", "0", name("api"))
            fetch(admin, "admin")
            call(*client, "up", "-d", "-t", "0")
            fetch(extra, "changed")
            for port in (api, alias, admin):
                closed(port)
            held.sendall(b"\r\n")
            with http.client.HTTPResponse(held) as response:
                response.begin()
                assert response.read().strip() == b"web"
        call("docker", "rm", "-f", name("web"))
        closed(web)
        fetch(db, "db")
        fetch(extra, "changed")
        call(*client, "up", "-d")
        fetch(web, "web")
    finally:
        call(*client, "down", "-t", "0")
    for port in ports:
        closed(port)
    # Bypass client preflight. A failed batch must release its first
    # listener and leave an unrelated live stack and connection intact.
    def start(label, *mappings, fail=False):
        flags = [flag for host in mappings for flag in ("-p", f"127.0.0.1:{host}:8080")]
        return call("docker", "run", "-d", "--network", "wick", "--name", label,
                    *flags, "busybox", *service(label)["command"], fail=fail)

    start("first", web)
    try:
        fetch(web, "first")
        with socket.socket() as busy:
            busy.bind(("127.0.0.1", 0))
            busy.listen()
            taken = busy.getsockname()[1]
            assert "network start failed" in start("blocked", api, taken, fail=True)
            closed(api)
            fetch(web, "first")
        start("second", api, taken)
        try:
            fetch(api, "second")
            fetch(taken, "second")
            assert set(call("docker", "port", "second", "8080/tcp").splitlines()) == {
                f"127.0.0.1:{api}", f"127.0.0.1:{taken}"}
        finally:
            call("docker", "rm", "-f", "second")
        closed(api)
        closed(taken)
        fetch(web, "first")
    finally:
        call("docker", "rm", "-f", "first")
    closed(web)
    print("Multiple services, aliases, inspect, conflicts, restart, replacement and teardown passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("socket")
    parser.add_argument("--wick", required=True)
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
