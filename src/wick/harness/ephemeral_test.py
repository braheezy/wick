"""Exercise real loopback TCP forwarding on an isolated installed engine."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

binary = Path(sys.argv[1]).resolve()
http = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def exercise(home):
    env = {"PATH": os.environ["PATH"], "HOME": str(home)}
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args):
        return subprocess.check_output([binary, *args], cwd=home, env=env,
                                       text=True, timeout=60).strip()

    def inspect(name):
        return json.loads(run("inspect", name))[0]

    def start(name, guest=80):
        run("start", name)
        record = inspect(name)
        mapping = record["NetworkSettings"]["Ports"][f"{guest}/tcp"]
        assert len(mapping) == 1 and mapping[0]["HostIp"] == "127.0.0.1"
        port = int(mapping[0]["HostPort"])
        assert 0 < port <= 65535
        address = f"127.0.0.1:{port}"
        assert run("port", name, str(guest)) == address
        listed = run("ps", "--format", "{{.Ports}}")
        assert address in listed, (address, listed, run("ps", "-a"), run("logs", name), run("engine", "logs")[-500:])
        for _ in range(50):
            try:
                with http.open("http://" + address, timeout=1) as response:
                    assert response.read(64).strip() == name.encode()
                hostname = record["Id"][:12]
                assert record["Config"]["Hostname"] == hostname
                assert run("exec", name, "hostname") == hostname
                assert run("exec", name, "cat", "/etc/hostname") == hostname
                assert run("exec", name, "sh", "-ec",
                           'echo "$HOSTNAME" >/dev/stdout; test ! -e /proc/sys/kernel; '
                           'test ! -e /sys/kernel; test ! -w /sys/devices/system/cpu/online; '
                           'grep -q "^cpu " /proc/stat; grep -q "^MemTotal" /proc/meminfo; '
                           'grep -q "^processor" /proc/cpuinfo; grep -q " /proc proc ro," /proc/mounts; '
                           'grep -q "^0" /sys/devices/system/cpu/online') == hostname
                assert run("exec", name, "id", "-u") == "65534"
                return port
            except OSError:
                time.sleep(0.1)
        raise AssertionError(address)

    def released(port):
        with socket.socket() as sock:
            sock.settimeout(1)
            assert sock.connect_ex(("127.0.0.1", port)) != 0

    try:
        run("pull", "busybox:1.37")
        unnamed = run("create", "-p", "127.0.0.1::8080", "busybox:1.37", "sleep", "60")
        run("start", unnamed)
        assert run("port", unnamed, "8080").startswith("127.0.0.1:")
        run("rm", "-f", unnamed)
        for name in ("first", "second"):
            run("create", "-p", "127.0.0.1::80", "--name", name, "busybox:1.37",
                "sh", "-ec", f"echo ready >/proc/self/fd/2; echo {name} >/tmp/index.html; exec httpd -f -p 80 -h /tmp")
            assert not inspect(name)["NetworkSettings"]["Ports"]
        first = start("first")
        second = start("second")
        assert first != second
        run("stop", "-t", "1", "first")
        released(first)
        assert not inspect("first")["NetworkSettings"]["Ports"]
        with socket.socket() as held:
            held.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            held.bind(("127.0.0.1", first))
            held.listen()
            replacement = start("first")
            assert replacement not in (first, second)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            fixed = probe.getsockname()[1]
        run("create", "--network", "wick", "-p", f"127.0.0.1:{fixed}:8080",
            "--name", "named", "busybox:1.37", "sh", "-c",
            "echo named >/tmp/index.html; exec httpd -f -p 8080 -h /tmp")
        assert start("named", 8080) == fixed
        run("rm", "-f", "named")
        released(fixed)
        run("rm", "-f", "first")
        released(replacement)
        run("rm", "-f", "second")
        released(second)
    finally:
        run("engine", "stop")


with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    exercise(Path(tmp))
