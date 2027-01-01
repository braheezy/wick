"""Verify Docker resolver configuration and actual guest DNS in a private VM."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
archive = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else None
image = "python:3-alpine"
# A real UDP resolver on the container's loopback. Resolve an unqualified
# name through libc's search list instead of depending on public DNS.
probe = """import json, socket, struct, sys, threading
from pathlib import Path
dns = socket.socket(type=socket.SOCK_DGRAM)
dns.bind(('127.0.0.1', 53))
def serve():
    while True:
        packet, peer = dns.recvfrom(512)
        if len(packet) < 12:
            continue
        index = 12
        labels = []
        while index < len(packet) and packet[index]:
            size = packet[index]
            index += 1
            labels.append(packet[index:index+size])
            index += size
        end = index + 5
        if end > len(packet):
            continue
        qtype, qclass = struct.unpack('!HH', packet[index+1:end])
        answer = b'.'.join(labels) == b'api.lab.test' and qtype == 1 and qclass == 1
        flags = 0x8180 if answer else 0x8183
        reply = packet[:2] + struct.pack('!HHHHH', flags, 1, int(answer), 0, 0)
        reply += packet[12:end]
        if answer:
            reply += b'\\xc0\\x0c' + struct.pack('!HHIH', 1, 1, 0, 4)
            reply += socket.inet_aton('192.0.2.17')
        dns.sendto(reply, peer)
threading.Thread(target=serve, daemon=True).start()
address = socket.gethostbyname('api')
assert address == '192.0.2.17', address
if sys.argv[1] == 'isolated':
    with socket.socket() as blocked:
        blocked.settimeout(.25)
        try:
            blocked.connect(('192.0.2.1', 80))
        except OSError:
            pass
        else:
            raise AssertionError('network none acquired an outbound route')
print(json.dumps({'address': address, 'resolver': Path('/etc/resolv.conf').read_text()}))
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

    flags = ["--dns=127.0.0.1", "--dns", "127.0.0.2",
             "--dns-search=lab.test", "--dns-search", "example.invalid",
             "--dns-opt=ndots:1", "--dns-option", "timeout:1", "--dns-opt=attempts:1"]
    expected = ("nameserver 127.0.0.1\nnameserver 127.0.0.2\n"
                "search lab.test example.invalid\noptions ndots:1 timeout:1 attempts:1\n")

    def exercise(binary, cli_env):
        def cli(*args, fail=False):
            return run(binary, *args, cli_env=cli_env, fail=fail)

        def inspect(name):
            return json.loads(cli("inspect", name))[0]

        def check_config(name):
            host = inspect(name)["HostConfig"]
            assert host["Dns"] == ["127.0.0.1", "127.0.0.2"], host
            assert host["DnsSearch"] == ["lab.test", "example.invalid"], host
            assert host["DnsOptions"] == ["ndots:1", "timeout:1", "attempts:1"], host

        def check_probe(output):
            result = json.loads(output)
            assert result == {"address": "192.0.2.17", "resolver": expected}, result

        for invalid in (
            ["--dns=::1"], ["--dns=not-an-ip"],
            ["--dns-opt=rotate\nnameserver 192.0.2.1"],
            ["--dns-search=bad..test"],
            ["--dns=127.0.0.1"] * 4,
            ["--dns=127.0.0.1", "--network=wick"],
            ["--dns-option=rotate", "-v", "dns-volume:/etc/resolv.conf"],
        ):
            cli("create", "--name", "dns-probe", *invalid, image, "true", fail=True)
        assert not cli("ps", "-aq")
        assert "dns-volume" not in cli("volume", "ls", "-q").splitlines()

        cli("container", "create", "--name", "dns-probe", "--network=none",
            "--read-only", *flags, image, "python", "-c", probe, "isolated")
        check_config("dns-probe")
        cli("start", "dns-probe")
        assert cli("wait", "dns-probe") == "0"
        check_probe(cli("logs", "dns-probe").splitlines()[-1])
        cli("restart", "dns-probe")
        assert cli("wait", "dns-probe") == "0"
        check_config("dns-probe")
        check_probe(cli("logs", "dns-probe").splitlines()[-1])
        cli("rm", "dns-probe")

        # The native fast foreground path has separate create serialization.
        check_probe(cli("run", "--rm", "--network", "none", *flags,
                        image, "python", "-c", probe, "isolated"))
        check_probe(cli("run", "--rm", *flags, image, "python", "-c", probe, "default"))
        assert cli("run", "--rm", image, "cat", "/etc/resolv.conf") == "nameserver 10.73.0.3"
        cli("run", "-d", "--name", "dns-probe", "--dns-search=.",
            "--dns-opt=rotate", image, "sleep", "120")
        host = inspect("dns-probe")["HostConfig"]
        assert host["DnsSearch"] == ["."] and host["DnsOptions"] == ["rotate"]
        assert cli("exec", "dns-probe", "cat", "/etc/resolv.conf") == (
            "nameserver 10.73.0.3\noptions rotate")
        cli("rm", "-f", "dns-probe")

        # Scoped service names must remain reachable with custom search and
        # options. Custom upstream nameservers are rejected on this bridge.
        cli("run", "-d", "--network", "wick", "--name", "dns-peer", image, "sleep", "120")
        cli("run", "-d", "--network", "wick", "--name", "dns-probe",
            "--dns-search=lab.test", "--dns-option=timeout:1", image, "sleep", "120")
        output = cli("exec", "dns-probe", "cat", "/etc/resolv.conf")
        assert output == "nameserver 10.74.0.1\nsearch lab.test\noptions timeout:1 ndots:0", output
        lookup = cli("exec", "dns-probe", "python", "-c",
                     "import socket; print(socket.gethostbyname('dns-peer'))")
        peer = inspect("dns-peer")["NetworkSettings"]["Networks"]
        assert lookup in {network["IPAddress"] for network in peer.values()}, (lookup, peer)
        cli("rm", "-f", "dns-probe")
        cli("rm", "-f", "dns-peer")
        assert not cli("ps", "-aq")

    try:
        run(wick, "engine", "start")
        if archive:
            run(wick, "load", "-i", archive)
        else:
            run(wick, "pull", image)
        exercise(wick, env)
        exercise("docker", docker_env)
    finally:
        run(wick, "engine", "stop")
print("Verified Docker/Wick DNS settings, local query, scoped discovery and restart")
