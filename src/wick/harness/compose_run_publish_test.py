"""Verify explicit one-off Compose port mappings, conflict checks and cleanup."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
server = """import os, select, socket
tcp = socket.socket()
tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
tcp.bind(('', 5000))
tcp.listen()
udp = socket.socket(type=socket.SOCK_DGRAM)
udp.bind(('', 5000))
while not os.path.exists('/tmp/release'):
    for sock in select.select([tcp, udp], [], [], .1)[0]:
        if sock is tcp:
            client, _ = tcp.accept()
            client.sendall(b'tcp')
            client.close()
        else:
            data, peer = udp.recvfrom(128)
            udp.sendto(b'udp:' + data, peer)
"""

with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    root = Path(home)
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    with ExitStack() as sockets:
        ports = []
        for _ in range(5):
            sock = sockets.enter_context(socket.socket())
            sock.bind(("127.0.0.1", 0))
            ports.append(sock.getsockname()[1])
    service_port, dep_port, tcp_port, udp_port, busy_port = ports

    image = "python:3-alpine"
    (root / "compose.yaml").write_text(json.dumps({
        "services": {
            "app": {"image": image, "ports": [f"127.0.0.1:{service_port}:5000"],
                    "depends_on": ["dep"], "command": ["python", "-c", server]},
            "dep": {"image": image, "ports": [f"127.0.0.1:{dep_port}:5000"],
                    "command": ["python", "-c", server]},
        }
    }))
    stack = ("compose", "-p", "publish-fixture")
    one_off = (*stack, "run", "--rm", "-T", "--name", "publish-job")

    def run(*args, prefix=(wick,), fail=False, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=timeout)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    for flags in (("-P", "-p", f"{tcp_port}:5000"), ("--publish", f"{tcp_port}:5000", "--service-ports"),
                  ("-p", "0"), ("-p", "80:80-81"), ("-p", "81-80:90-91"),
                  ("-p", "192.0.2.1:18080:80"), ("-p", "18080:80/sctp"),
                  ("-p", "18080:65536"), ("-p", "18080:80") * 9):
        run(*one_off, *flags, "app", "true", fail=True, timeout=10)
    assert not (root / ".wick").exists()

    # The pinned Compose CLI rejects the same conflicting flag combinations
    # without contacting a daemon.
    reference_env = {**env, "DOCKER_HOST": f"unix://{root}/missing.sock"}
    for flags in (("-P", "-p", f"{tcp_port}:5000"), ("-p", f"{tcp_port}:5000", "--service-ports")):
        result = subprocess.run(["docker-compose", "-p", "reference", "run", "--rm", *flags,
                                 "app", "true"], cwd=root, env=reference_env,
                                capture_output=True, text=True, timeout=10)
        assert result.returncode and "--service-ports and --publish are incompatible" in result.stderr, result

    def fetch(port):
        for _ in range(50):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=1) as conn:
                    if conn.recv(3) == b"tcp":
                        return
            except OSError:
                pass
            time.sleep(0.1)
        raise AssertionError(port)

    def closed(port):
        with socket.socket() as sock:
            sock.settimeout(1)
            assert sock.connect_ex(("127.0.0.1", port)) != 0, port

    def udp_echo(port):
        with socket.socket(type=socket.SOCK_DGRAM) as sock:
            sock.settimeout(3)
            sock.sendto(b"probe", ("127.0.0.1", port))
            assert sock.recvfrom(64) == (b"udp:probe", ("127.0.0.1", port))

    child = None
    try:
        run("pull", image)
        run(*stack, "up", "-d", "dep")
        dep = run(*stack, "ps", "-q", "dep")
        fetch(dep_port)
        run(*one_off, "-p", f"127.0.0.1:{dep_port}:5000", "app", "true", fail=True)
        with socket.socket() as busy:
            busy.bind(("127.0.0.1", busy_port))
            busy.listen()
            run(*one_off, "-p", f"127.0.0.1:{tcp_port}:5000",
                "-p", f"127.0.0.1:{busy_port}:5000", "app", "true", fail=True)
        assert run("ps", "-aq", "--no-trunc") == dep
        closed(tcp_port)
        fetch(dep_port)

        child = subprocess.Popen([wick, *one_off, "-p", f"127.0.0.1:{tcp_port}:5000",
                                  f"--publish=127.0.0.1:{udp_port}:5000/udp", "app"],
                                 cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        fetch(tcp_port)
        udp_echo(udp_port)
        closed(service_port)
        fetch(dep_port)
        expected = {"5000/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(tcp_port)}],
                    "5000/udp": [{"HostIp": "127.0.0.1", "HostPort": str(udp_port)}]}
        docker = ("docker", "-H", run("engine", "socket"))
        for client in ((wick,), docker):
            row = json.loads(run("inspect", "publish-job", prefix=client))[0]
            assert row["HostConfig"]["PortBindings"] == expected, row
            assert row["NetworkSettings"]["Ports"] == expected, row
            assert row["HostConfig"]["AutoRemove"]
        run("exec", "publish-job", "touch", "/tmp/release")
        stdout, stderr = child.communicate(timeout=20)
        assert child.returncode == 0, (stdout, stderr)
        child = None
        run("inspect", "publish-job", fail=True)
        closed(tcp_port)
        with socket.socket(type=socket.SOCK_DGRAM) as free:
            free.bind(("127.0.0.1", udp_port))
        fetch(dep_port)

        assert run(*one_off, "app", "echo", "--publish", "guest") == "--publish guest"
        run(*stack, "up", "-d", "app")
        fetch(service_port)
        assert run(*stack, "ps", "-q", "dep") == dep
        run(*stack, "down", "-t", "0")
        closed(service_port)
        closed(dep_port)
        assert not run("ps", "-aq")

        # Each replica gets separate listeners. Reconciliation uses requests,
        # so assigned ports and IDs remain stable across a second up.
        service = dict(image=image, command=["python", "-c", server], scale=2,
                       ports=["127.0.0.1::5000", "127.0.0.1:41100-41163:5000/udp"])
        (root / "compose.yaml").write_text(json.dumps({"services": {"app": service}}))
        run(*stack, "up", "-d")
        ids = run(*stack, "ps", "-q", "app")
        assert len(ids.splitlines()) == 2, ids
        endpoints = []
        for index in (1, 2):
            tcp = run(*stack, "port", "--index", str(index), "app", "5000")
            udp = run(*stack, "port", "--index", str(index), "--protocol", "udp", "app", "5000")
            assert tcp.startswith("127.0.0.1:") and udp.startswith("127.0.0.1:")
            a, b = int(tcp.split(":")[1]), int(udp.split(":")[1])
            assert a > 0 and 41100 <= b <= 41163
            fetch(a)
            udp_echo(b)
            endpoints.append((a, b))
        assert all(x != y for x, y in zip(*endpoints))
        run(*stack, "up", "-d")
        assert run(*stack, "ps", "-q", "app") == ids
        for a, b in endpoints:
            fetch(a)
            udp_echo(b)
        run(*stack, "down", "-t", "0")
        for a, b in endpoints:
            closed(a)
            with socket.socket(type=socket.SOCK_DGRAM) as free:
                free.bind(("127.0.0.1", b))
    finally:
        if child is not None:
            if child.poll() is None:
                child.terminate()
            child.communicate(timeout=10)
        run("engine", "stop")
    print("Verified Compose run publish, TCP/UDP, conflicts, inspect, dependency ports and cleanup")
