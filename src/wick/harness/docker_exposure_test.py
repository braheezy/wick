"""Verify exposed metadata and publish-all TCP/UDP on a disposable Wick VM."""
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tarfile
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
archive = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else None
base = "python:3-alpine"
tag = "exposure-fixture:local"
server = """import select, socket
ports = {}
for port in (5000, 5001):
    sock = socket.socket()
    sock.bind(('', port))
    sock.listen()
    ports[sock] = port
udp = socket.socket(type=socket.SOCK_DGRAM)
udp.bind(('', 5000))
print('ready', flush=True)
while True:
    for sock in select.select([*ports, udp], [], [], .1)[0]:
        if sock is udp:
            data, peer = udp.recvfrom(128)
            udp.sendto(b'udp:' + data, peer)
        else:
            client, _ = sock.accept()
            client.sendall(('tcp:' + str(ports[sock])).encode())
            client.close()
"""

with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
    home = Path(directory)
    state = home / ".wick"
    state.mkdir(mode=0o700)
    (state / "settings.json").write_text(json.dumps({
        "cpus": 2, "memory_gib": 2, "root_disk_gib": 2,
        "volume_disk_gib": 1, "idle_seconds": 0,
    }))
    env = dict(HOME=directory, PATH=os.environ["PATH"])
    docker_env = dict(env, DOCKER_HOST=f"unix://{state / 'docker.sock'}",
                      DOCKER_API_VERSION="1.52")

    def run(binary, *args, cli_env=env, fail=False):
        result = subprocess.run([binary, *args], cwd=directory, env=cli_env,
                                capture_output=True, text=True, timeout=120)
        assert (result.returncode != 0) == fail, result
        return result.stdout.strip()

    def seed_image():
        saved = subprocess.check_output(["docker", "save", base], env=docker_env, timeout=60)
        output = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(saved)) as source, tarfile.open(
                fileobj=output, mode="w", format=tarfile.USTAR_FORMAT) as target:
            record, = json.load(source.extractfile("manifest.json"))
            config = json.load(source.extractfile(record["Config"]))
            config["config"]["ExposedPorts"] = {"5000/tcp": {}, "5000/udp": {}}
            record.update(Config="config.json", RepoTags=[tag])
            for name, data in (("manifest.json", json.dumps([record]).encode()),
                               ("config.json", json.dumps(config).encode())):
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                target.addfile(entry, io.BytesIO(data))
            for layer in record["Layers"]:
                target.addfile(source.getmember(layer), source.extractfile(layer))
        subprocess.run(["docker", "load"], env=docker_env, input=output.getvalue(),
                       capture_output=True, check=True, timeout=60)

    def spare_port():
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            return sock.getsockname()[1]

    def released(port, protocol=socket.SOCK_STREAM, wildcard=False):
        with socket.socket(type=protocol) as sock:
            if protocol == socket.SOCK_STREAM:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("0.0.0.0" if wildcard else "127.0.0.1", port))

    def tcp_echo(port, guest):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=1) as peer:
                    assert peer.recv(64) == f"tcp:{guest}".encode()
                    return
            except OSError:
                time.sleep(0.05)
        raise AssertionError((port, guest))

    def udp_echo(port):
        with socket.socket(type=socket.SOCK_DGRAM) as peer:
            peer.settimeout(1)
            peer.sendto(b"probe", ("127.0.0.1", port))
            payload, address = peer.recvfrom(64)
            assert (payload, address) == (b"udp:probe", ("127.0.0.1", port))

    def exercise(binary, cli_env):
        def cli(*args, fail=False):
            return run(binary, *args, cli_env=cli_env, fail=fail)

        def inspect(name):
            return json.loads(cli("inspect", name))[0]

        def listed(name):
            return cli("ps", "--filter", "name=" + name, "--format", "{{.Ports}}")

        for flags in (["-P", "--network=none"], ["-P", "--expose=1000-1008"],
                      ["-P", "--expose=123/sctp"], ["--expose=1-65"]):
            cli("create", "--name", "exposure", *flags, tag, "sleep", "120", fail=True)
        assert not cli("ps", "-aq")

        unbound = spare_port()
        cli("container", "run", "-d", "--name", "exposure",
            "-P", "--publish-all=false", "--expose=5001-5002/tcp",
            "--expose", f"{unbound}/tcp", "--expose=123/sctp", tag, "sleep", "120")
        row = inspect("exposure")
        expected = {"5000/tcp", "5000/udp", "5001/tcp", "5002/tcp",
                    f"{unbound}/tcp", "123/sctp"}
        assert set(row["Config"]["ExposedPorts"]) == expected, row
        assert row["NetworkSettings"]["Ports"] == dict.fromkeys(expected), row
        assert not row["HostConfig"]["PublishAllPorts"]
        assert not row["HostConfig"]["PortBindings"]
        assert not cli("port", "exposure")
        cli("container", "port", "exposure", "5000", fail=True)
        assert cli("ps", "-q", "--filter", "expose=5001/tcp")
        assert not cli("ps", "-q", "--filter", "publish=5001/tcp")
        assert "5000-5002/tcp" in listed("exposure")
        reference = run("docker", "ps", "--filter", "name=exposure",
                        "--format", "{{.Ports}}", cli_env=docker_env)
        assert listed("exposure") == reference
        released(unbound, wildcard=True)
        cli("rm", "-f", "exposure")

        # A fixed listener conflict must roll back automatic mappings and
        # leave the existing host listener and container name reusable.
        with socket.socket() as occupied:
            occupied.bind(("127.0.0.1", 0))
            occupied.listen()
            occupied.settimeout(2)
            busy = occupied.getsockname()[1]
            cli("create", "--name", "exposure", "-P",
                "-p", f"127.0.0.1:{busy}:5000/tcp", tag, "sleep", "120")
            cli("start", "exposure", fail=True)
            assert not cli("ps", "-q")
            if cli("ps", "-aq", "--filter", "name=exposure"):
                cli("rm", "exposure")
            with socket.create_connection(("127.0.0.1", busy), timeout=2):
                client, _ = occupied.accept()
                client.close()

        with socket.socket() as first, socket.socket() as second:
            first.bind(("127.0.0.1", 0))
            second.bind(("127.0.0.1", 0))
            fixed = [first.getsockname()[1], second.getsockname()[1]]
        cli("container", "create", "--name", "exposure", "-P", "--expose=5001",
            "-p", f"127.0.0.1:{fixed[0]}:5000/tcp",
            "-p", f"127.0.0.1:{fixed[1]}:5000/tcp",
            tag, "python", "-c", server)
        created = inspect("exposure")
        assert set(created["Config"]["ExposedPorts"]) == {"5000/tcp", "5000/udp", "5001/tcp"}
        assert created["HostConfig"]["PublishAllPorts"]
        assert set(created["HostConfig"]["PortBindings"]) == {"5000/tcp"}
        assert {int(p["HostPort"]) for p in created["HostConfig"]["PortBindings"]["5000/tcp"]} == set(fixed)
        assert not created["NetworkSettings"]["Ports"]

        def verify():
            ports = inspect("exposure")["NetworkSettings"]["Ports"]
            assert set(ports) == {"5000/tcp", "5000/udp", "5001/tcp"}
            assert {int(p["HostPort"]) for p in ports["5000/tcp"]} == set(fixed)
            assert all(p["HostIp"] == "127.0.0.1" for p in ports["5000/tcp"])
            assert len(ports["5000/udp"]) == len(ports["5001/tcp"]) == 1
            assert ports["5000/udp"][0]["HostIp"] == ports["5001/tcp"][0]["HostIp"] == "0.0.0.0"
            udp = int(ports["5000/udp"][0]["HostPort"])
            tcp = int(ports["5001/tcp"][0]["HostPort"])
            for host_port in fixed:
                tcp_echo(host_port, 5000)
            tcp_echo(tcp, 5001)
            udp_echo(udp)
            assert set(cli("port", "exposure", "5000").splitlines()) == {
                f"127.0.0.1:{port}" for port in fixed}
            assert cli("port", "exposure", "5000/udp") == f"0.0.0.0:{udp}"
            assert cli("ps", "-q", "--filter", f"publish={tcp}/tcp")
            reference = run("docker", "ps", "--filter", "name=exposure",
                            "--format", "{{.Ports}}", cli_env=docker_env)
            assert listed("exposure") == reference, (listed("exposure"), reference)
            return tcp, udp

        cli("start", "exposure")
        tcp, udp = verify()
        cli("stop", "-t", "0", "exposure")
        for port in fixed:
            released(port)
        released(tcp, wildcard=True)
        released(udp, socket.SOCK_DGRAM, wildcard=True)
        assert not inspect("exposure")["NetworkSettings"]["Ports"]
        # Force newly allocated dynamic ports on restart while the explicit
        # bindings must retain their host ports.
        with socket.socket() as held_tcp, socket.socket(type=socket.SOCK_DGRAM) as held_udp:
            held_tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            held_tcp.bind(("0.0.0.0", tcp))
            held_tcp.listen()
            held_udp.bind(("0.0.0.0", udp))
            cli("start", "exposure")
            new_tcp, new_udp = verify()
            assert (new_tcp != tcp and new_udp != udp)
        cli("rm", "-f", "exposure")
        released(new_tcp, wildcard=True)
        released(new_udp, socket.SOCK_DGRAM, wildcard=True)
        assert not cli("ps", "-aq")

        if binary == wick:
            # The optimized attached create path must also send -P and
            # exposed metadata, then reclaim the listener on auto-remove.
            with subprocess.Popen(
                [wick, "run", "--rm", "-P", "--expose=5001", base, "python", "-c", server],
                cwd=directory, env=cli_env, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True,
            ) as attached:
                try:
                    deadline = time.monotonic() + 10
                    name = ""
                    while time.monotonic() < deadline and attached.poll() is None:
                        name = cli("ps", "-q")
                        if name:
                            break
                        time.sleep(0.05)
                    assert name, f"attached process exited: {attached.poll()}"
                    row = inspect(name)
                    assert row["HostConfig"]["PublishAllPorts"]
                    published = int(row["NetworkSettings"]["Ports"]["5001/tcp"][0]["HostPort"])
                    tcp_echo(published, 5001)
                    cli("stop", "-t", "0", name)
                    _, error = attached.communicate(timeout=10)
                    assert attached.returncode == 137, error
                    released(published, wildcard=True)
                    assert not cli("ps", "-aq")
                finally:
                    if attached.poll() is None:
                        attached.kill()
                        attached.wait(timeout=5)

    try:
        run(wick, "engine", "start")
        if archive:
            run(wick, "load", "-i", archive)
        else:
            run(wick, "pull", base)
        seed_image()
        exercise(wick, env)
        exercise("docker", docker_env)
    finally:
        run(wick, "engine", "stop")
print("Verified Docker/Wick exposed ports, publish-all, TCP/UDP and listener cleanup")
