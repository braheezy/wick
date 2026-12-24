"""Docker Engine v1.52 attach. Compare direct API streams and guest-only work."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import socket
import struct

from capacity_bench import usage
from lifecycle_bench import subscribe

MIB = 64
SIZE = MIB << 20
BLOCK = bytes(128 << 10)


def transfer(bench, command, *, stdin=False, send_buffer=None, output=SIZE, expected=None):
    with ExitStack() as stack:
        container = bench.api("POST", "/containers/create", dict(
            Image="alpine", Cmd=command, AttachStdout=True, AttachStderr=True,
            OpenStdin=stdin, AttachStdin=stdin, HostConfig=dict(NetworkMode="none", AutoRemove=True)))
        base = "/containers/" + container["Id"]
        route = base + "/attach?stream=1&stdout=1&stderr=1" + ("&stdin=1" if stdin else "")
        stream, sock = subscribe(stack, bench.path, route, True, duplex=True, send_buffer=send_buffer)
        wait = subscribe(stack, bench.path, base+"/wait?condition=removed", False)
        bench.api("POST", base+"/start")
        if stdin:
            for _ in range(SIZE // len(BLOCK)):
                sock.sendall(BLOCK)
            sock.shutdown(socket.SHUT_WR)
        total = 0
        result = bytearray()
        while header := stream.read(8):
            kind, padding, length = struct.unpack(">B3sI", header)
            if kind != 1 or padding != bytes(3) or not 0 < length <= len(BLOCK):
                raise RuntimeError(("bad stream header", header))
            chunk = stream.read(length)
            total += len(chunk)
            if len(chunk) != length or total > (64 if expected is not None else output):
                raise RuntimeError(("unexpected payload", total))
            if expected is not None:
                result.extend(chunk)
        if expected is not None:
            if result.strip() != expected:
                raise RuntimeError(("wrong guest result", result))
        elif total != output:
            raise RuntimeError(("wrong byte count", total, result))
        if json.loads(wait.read(512))["StatusCode"] != 0:
            raise RuntimeError("guest failed")


def run(bench):
    bench.cli("pull", "-q", "alpine", timeout=300)
    head = ["head", "-c", str(SIZE), "/dev/zero"]
    dd = ["sh", "-ec", f"dd if=/dev/zero bs=128k count={SIZE // len(BLOCK)} 2>/dev/null"]
    count = str(SIZE).encode()

    def read(buffer):
        transfer(bench, ["wc", "-c"], stdin=True, send_buffer=buffer, expected=count)

    def both(consumer):
        with ThreadPoolExecutor(2) as pool:
            writer = pool.submit(transfer, bench, dd)
            consumer()
            writer.result()

    def sink():
        # Reuse the same ingress path with a bulk consumer. The shell
        # emits a sentinel after cat has consumed the stream to EOF.
        transfer(bench, ["sh", "-ec", "cat >/dev/null && echo done"],
                 stdin=True, send_buffer=512 << 10, expected=b"done")

    cases = [
        ("guest.head", lambda: transfer(bench, ["sh", "-ec", " ".join(head)+" >/dev/null"], output=0)),
        ("guest.wc", lambda: transfer(bench, ["sh", "-ec", dd[-1]+" | wc -c"], expected=count)),
        ("api.head", lambda: transfer(bench, head)),
        ("api.dd", lambda: transfer(bench, dd)),
        ("api.stdin", lambda: read(None)),
        ("api.stdin.large", lambda: read(512 << 10)),
        ("api.sink", sink),
        ("api.concurrent", lambda: both(lambda: read(512 << 10))),
        ("api.concurrent.bulk", lambda: both(sink)),
    ]

    def timed(action):
        start, _ = usage(bench.vm_pid)
        action()
        end, _ = usage(bench.vm_pid)
        return dict(vm_cpu_ns=int(end - start))

    for name, action in cases:
        amount = MIB * (2 if name.startswith("api.concurrent") else 1)
        if not bench.measure(name, lambda: timed(action), "MiB/s", amount):
            return False
    return True
