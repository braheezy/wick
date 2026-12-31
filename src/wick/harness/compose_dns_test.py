"""Verify Compose discovery and per-service DNS failover on an internal bridge."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
# RFC 1035 section 4.1. Return a distinct A record from each loopback
# server. Any forwarded local aliases would receive the wrong address.
server = r"""
import socket, sys
sock = socket.socket(type=socket.SOCK_DGRAM)
sock.bind(('127.0.0.1', 53))
while True:
    data, peer = sock.recvfrom(512)
    answer = bytes.fromhex('c00c00010001000000000004') + socket.inet_aton(sys.argv[1])
    sock.sendto(data[:2] + bytes.fromhex('81800001000100000000') + data[12:] + answer, peer)
"""
check = """
import socket, sys
assert socket.gethostbyname('neighbor.dev') == socket.gethostbyname('peer')
assert socket.gethostbyname('peer') != sys.argv[1]
assert socket.gethostbyname('remote.test') == sys.argv[1]
"""
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    image = "python:3-alpine"
    addresses = {"a": "192.0.2.20", "b": "192.0.2.21"}
    services = {"peer": {"image": image, "command": ["sleep", "180"]}}
    for name, address in addresses.items():
        services[name] = {
            "image": image, "command": ["python", "-c", server, address],
            "links": ["peer:neighbor.dev"], "dns": ["127.0.0.2", "127.0.0.1"],
        }
    Path(home, "compose.yaml").write_text(json.dumps({
        "services": services, "networks": {"default": {"internal": True}},
    }))

    def run(*args):
        result = subprocess.run([wick, *args], cwd=home, env=env, timeout=120,
                                text=True, capture_output=True)
        assert result.returncode == 0, (args, result.stdout, result.stderr)

    stack = ("compose", "-p", "dnscheck")
    try:
        run("engine", "start")
        run("pull", image)
        run(*stack, "up", "-d")
        for name in ("a", "b", "a"):
            run(*stack, "exec", "-T", name, "python", "-c", check, addresses[name])
            if name == "b":
                run(*stack, "restart", "a")
        run(*stack, "down")
    finally:
        run("engine", "stop")
