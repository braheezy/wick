"""Warm attached lifecycle. Docker Engine API 1.52, separate Unix connections."""
from contextlib import ExitStack
import json
import os
import shlex
import socket
import statistics
import subprocess

from architecture_bench import WARMUPS, now
import parity_bench


def subscribe(stack, path, route, upgrade, *, duplex=False, send_buffer=None):
    sock = stack.enter_context(socket.socket(socket.AF_UNIX))
    sock.settimeout(10)
    if send_buffer:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, send_buffer)
    sock.connect(path)
    extra = "Connection: Upgrade\r\nUpgrade: tcp" if upgrade else "Connection: close"
    sock.sendall((f"POST /v1.52{route} HTTP/1.1\r\nHost: localhost\r\n"
                  f"{extra}\r\nContent-Length: 0\r\n\r\n").encode())
    stream = stack.enter_context(sock.makefile("rb"))
    status = stream.readline(512).split()[1]
    if status != (b"101" if upgrade else b"200"):
        raise RuntimeError((route, status))
    for _ in range(32):
        if stream.readline(512) == b"\r\n":
            return (stream, sock) if duplex else stream
    raise RuntimeError("invalid headers")


def attached(bench):
    with ExitStack() as stack:
        start = now()
        container = bench.api("POST", "/containers/create", dict(
            Image="alpine", Cmd=["true"], AttachStdout=True, AttachStderr=True,
            HostConfig=dict(NetworkMode="none", AutoRemove=True)))
        created = now()
        base = "/containers/" + container["Id"]
        output = subscribe(stack, bench.path, base+"/attach?stream=1&stdout=1&stderr=1", True)
        wait = subscribe(stack, bench.path, base+"/wait?condition=removed", False)
        ready = now()
        bench.api("POST", base+"/start")
        started = now()
        if output.read(1) or json.loads(wait.read(512))["StatusCode"] != 0:
            raise RuntimeError("unexpected guest output or exit")
        return dict(create=created-start, attach_wait=ready-created,
                    start=started-ready, completion=now()-started)


def run(probe, staging, kernel, output, seed, client=None):
    def measure(bench):
        print(bench.cli("--version").decode().strip(), flush=True)
        args = ["run", "--rm", "--network", "none", "alpine"]
        def check(cmd, status=0, out=b"", err=b""):
            p = subprocess.run([client, *args, *cmd], env=bench.env, capture_output=True, timeout=30)
            if (p.returncode, p.stdout, p.stderr) != (status, out, err):
                raise RuntimeError((cmd, p.returncode, p.stdout, p.stderr))
        if client:
            # A fresh store forces the native client's 404 -> pull -> retry path.
            check(["echo", 'quoted "value"'], out=b'quoted "value"\n')
        else:
            bench.cli("pull", "-q", "alpine", timeout=300)
        phases = []
        if not bench.measure("api.attached", lambda: attached(bench), check=phases.append):
            raise RuntimeError("attached API failed")
        for key in phases[0]:
            print(key, "us", statistics.median(p[key] for p in phases[WARMUPS:])/1000)
        command = [*args, "true"]
        if not bench.measure("cli.run", lambda: bench.cli(*command, discard=True)):
            raise RuntimeError("docker failed")
        if client:
            def native():
                subprocess.run([client, *command], env=bench.env, stdout=subprocess.DEVNULL,
                               stderr=subprocess.PIPE, timeout=15, check=True)
            if not bench.measure("native.run", native):
                raise RuntimeError("native client failed")
            if tool := os.environ.get("WICK_HYPERFINE"):
                subprocess.run([tool, "-N", "--warmup", "3", "--runs", "30",
                                "--export-json", output+".hyperfine.json",
                                shlex.join(["docker", *command]), shlex.join([client, *command])],
                               env=bench.env, check=True, timeout=120)
            check(["sh", "-c", "echo ok; echo warning >&2; exit 17"], 17, b"ok\n", b"warning\n")
            check(["sh", "-c", "exec 1>&- 2>&-; sleep 0.05; exit 9"], 9)
            check(["sh", "-c", "exec 1>&- 2>&-; sleep 10"], 124)
            check(["true"])
            print("verified cold pull, streams, late exit, timeout and recovery")
    parity_bench.wick(probe, staging, kernel, "serve", output, seed, runner=measure)
