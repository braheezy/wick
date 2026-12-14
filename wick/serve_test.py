"""Long-lived named-socket sessions. Each case owns one disposable VM."""
from pathlib import Path
import http.client
import json
import select
import signal
import socket
import subprocess
import time


def run(vm, docker, env, stage, mode):
    path = env["DOCKER_HOST"].removeprefix("unix://")

    def cli(*args):
        return subprocess.check_output([docker, *args], env=env, timeout=25)

    def request(method, route, status, body=None):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(path)
            data = json.dumps(body).encode() if body else b""
            head = (f"{method} {route} HTTP/1.1\r\nHost: wick\r\n"
                    f"Content-Length: {len(data)}\r\n\r\n")
            sock.sendall(head.encode() + data)
            with http.client.HTTPResponse(sock) as response:
                response.begin()
                payload = response.read()
                if response.status != status:
                    raise RuntimeError((route, status, response.status, payload))
                return payload

    if mode == "--serve-idle":
        cli("ps")
        time.sleep(16)
        cli("ps")
        with socket.socket(socket.AF_UNIX) as slow:
            slow.connect(path)
            slow.sendall(b"GET /_ping HTTP/1.1\r\n")
            time.sleep(0.1)
            vm.send_signal(signal.SIGINT)
            vm.wait(timeout=5)
        return

    live = mode == "--serve-pull"
    if live:
        service = ("alpine", "sleep", "60")
        foreground = ("alpine", "echo", "ok")
        command = ("echo", "restricted")
    else:
        service = ("wick-test", "service")
        foreground = ("wick-test", "ok")
        command = ("check", "policy")
    # A lost create client must not permanently occupy the only slot.
    orphan = cli("create", "--name", "svc", *service).decode().strip()
    if cli("inspect", "-f", "{{.State.Status}}", orphan[:12]) != b"created\n":
        raise RuntimeError("created container not visible")
    cli("rm", orphan[:12])
    if list(Path(stage).iterdir()) or cli("ps", "-aq"):
        raise RuntimeError("abandoned create retained state")
    ids = set()
    stale = None
    for index in range(21):
        if index % 3 == 1:
            if cli("run", "--rm", *foreground) != b"ok\n":
                raise RuntimeError("foreground output")
        else:
            key = cli("run", "-d", "--name", "svc", "--pids-limit=8", *service).decode().strip()
            if len(key) != 64 or key in ids or cli("ps", "--no-trunc", "-q").decode().strip() != key:
                raise RuntimeError(("container identity", key))
            ids.add(key)
            if cli("inspect", "-f", "{{.Id}}", key[:12]).decode().strip() != key:
                raise RuntimeError("wrong short ID")
            if cli("exec", "svc", *command) != b"restricted\n":
                raise RuntimeError("exec output")
            if index == 0:
                data = {"Cmd": command, "AttachStdout": True, "AttachStderr": True}
                token = json.loads(request("POST", f"/containers/{key}/exec", 201, data))["Id"]
                stale = key, token
                if not live:
                    for _ in range(260):
                        if cli("exec", "svc", *command) != b"restricted\n":
                            raise RuntimeError("exec wrap")
                    request("GET", f"/exec/{token}/json", 404)
                    print("verified exec serial reuse", flush=True)
            elif index % 9 == 0:
                old, token = stale
                request("POST", f"/containers/{old}/kill", 404)
                request("POST", f"/containers/{old[:12]}/kill", 404)
                request("GET", f"/exec/{token}/json", 404)
            cli("stop", "-t", "0", "svc")
            cli("rm", "svc")
        if list(Path(stage).iterdir()):
            raise RuntimeError("staging leaked across generations")
    print("verified 21 starts on one socket", flush=True)
    if live:
        request("POST", "/wick/shutdown", 202)
        return
    cli("run", "-d", "--name", "svc", *service)
    with subprocess.Popen([docker, "exec", "svc", "check", "hold-exec"], env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            if not select.select([child.stdout], [], [], 5)[0] or child.stdout.readline() != b"busy\n":
                raise RuntimeError("exec never started")
            vm.terminate()
            vm.wait(timeout=6)
            if child.wait(timeout=2) not in (125, 137):
                raise RuntimeError(("exec termination", child.returncode, child.communicate()))
        finally:
            child.kill()
