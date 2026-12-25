"""Exercise loopback TCP and UDP on one port in a disposable managed VM."""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

SERVER = """import socket,select
tcp=socket.socket()
tcp.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
tcp.bind(('',5000))
tcp.listen()
udp=socket.socket(type=socket.SOCK_DGRAM)
udp.bind(('',5000))
while True:
    for sock in select.select([tcp,udp],[],[])[0]:
        if sock is tcp:
            client,_=tcp.accept()
            client.sendall(b'tcp')
            client.close()
        else:
            data,peer=udp.recvfrom(65535)
            print(len(data),peer,flush=True)
            udp.sendto(b'udp:'+data,peer)
"""


def exercise(wick, root):
    env = dict(HOME=str(root), PATH=os.environ["PATH"], TERM="dumb",
               DOCKER_HOST=f"unix://{root}/.wick/docker.sock")

    def call(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=root, env=env, capture_output=True,
                                text=True, timeout=180)
        if bool(result.returncode) != fail:
            raise AssertionError((args, result.returncode, result.stdout, result.stderr))
        return result.stderr if fail else result.stdout

    def compose(*args, **kwargs):
        return call("compose", "-p", "mixed", *args, **kwargs)

    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        addr = probe.getsockname()
    port = addr[1]
    service = dict(image="python:3-alpine", command=["python", "-c", SERVER],
                   ports=[f"{port}:5000/tcp", f"{port}:5000/udp"])
    (root / "compose.yaml").write_text(json.dumps(dict(services=dict(logstash=service))))

    def verify():
        for _ in range(50):
            try:
                with socket.create_connection(addr, timeout=1) as tcp:
                    if tcp.recv(3) == b"tcp":
                        break
            except OSError:
                pass
            time.sleep(.1)
        else:
            raise AssertionError(compose("logs", "logstash"))
        with socket.socket(type=socket.SOCK_DGRAM) as udp:
            udp.settimeout(3)
            for data in (b"first", b"next\x00packet", b"", bytes(range(256)) * 16):
                udp.sendto(data, addr)
                try:
                    reply = udp.recvfrom(65535)
                    assert reply == (b"udp:" + data, addr), (data, reply)
                except socket.timeout:
                    raise AssertionError((len(data), compose("logs", "logstash")))

            with socket.socket(type=socket.SOCK_DGRAM) as other:
                other.settimeout(3)
                udp.sendto(b"one", addr)
                other.sendto(b"two", addr)
                assert other.recvfrom(32) == (b"udp:two", addr)
                assert udp.recvfrom(32) == (b"udp:one", addr)

    call("engine", "start")
    try:
        call("pull", service["image"])
        with socket.socket(type=socket.SOCK_DGRAM) as busy:
            busy.bind(addr)
            assert "already in use" in compose("up", "-d", fail=True)
        compose("up", "-d")
        try:
            ports = compose("ps")
            for proto in ("tcp", "udp"):
                assert f"{port}->5000/{proto}" in ports, ports
            inspected = json.loads(call("inspect", "mixed-logstash-1"))[0]
            mappings = inspected["NetworkSettings"]["Ports"]
            for proto in ("tcp", "udp"):
                assert mappings[f"5000/{proto}"][0]["HostPort"] == str(port), mappings
            verify()
            compose("stop", "-t0")
            compose("start")
            verify()
        finally:
            compose("down", "-t0")
        with socket.socket(type=socket.SOCK_DGRAM) as free:
            free.bind(addr)
    finally:
        log = root / ".wick" / "wick-engine.log"
        if log.exists() and "panic" in log.read_text(errors="replace"):
            print(log.read_text(errors="replace")[-1800:])
        call("engine", "stop")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wick", default="/opt/homebrew/bin/wick")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(parser.parse_args().wick).resolve(), Path(directory))
    print("TCP/UDP Compose checks passed")
