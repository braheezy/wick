"""Check detached exec through native Wick, Docker CLI and Engine API."""
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, cli=binary, expected=0, timeout=45):
        result = subprocess.run([cli, *args], cwd=tmp, env=env, timeout=timeout,
                                capture_output=True, text=True)
        assert result.returncode == expected, (args, result)
        return result.stdout, result.stderr

    def api(method, route, body=None, status=200):
        with socket.socket(socket.AF_UNIX) as peer:
            peer.settimeout(10)
            peer.connect(str(home / ".wick/docker.sock"))
            data = json.dumps(body).encode() if body is not None else b""
            peer.sendall(f"{method} /v1.52{route} HTTP/1.1\r\nHost: localhost\r\n"
                         f"Content-Type: application/json\r\nContent-Length: {len(data)}\r\n"
                         "Connection: close\r\n\r\n".encode() + data)
            response = http.client.HTTPResponse(peer)
            response.begin()
            payload = response.read()
            assert response.status == status, (route, response.status, payload)
            return json.loads(payload) if payload else None

    def wait_marker(marker):
        # Each container has one exec slot. Wait for completion before probing it.
        for _ in range(100):
            result = subprocess.run([binary, "exec", "app", "cat", marker], cwd=tmp,
                                    env=env, timeout=10, capture_output=True, text=True)
            if result.returncode == 0:
                assert result.stdout == "done\n", result
                return
            time.sleep(0.05)
        raise AssertionError(f"detached exec did not finish: {marker}")

    try:
        run("run", "-d", "--name", "app", "alpine", "sleep", "120")
        for flags, marker in ((["--detach"], "/tmp/long"),
                              (["-d"], "/tmp/short"),
                              (["-dt"], "/tmp/tty")):
            assert run("container", "exec", *flags, "app", "sh", "-c",
                       f"sleep 3; head -c 65536 /dev/zero; echo err >&2; echo done >{marker}",
                       timeout=2) == ("", "")
            wait_marker(marker)
        assert run("container", "exec", "--detach=false", "app", "echo", "attached")[0] == "attached\n"
        assert run("container", "exec", "--detach=false", "app", "sh", "-c", "exit 23", expected=23) == ("", "")
        key = api("POST", "/containers/app/exec", {"Cmd": ["sh", "-c", "sleep 2; exit 23"]}, 201)["Id"]
        route = f"/exec/{key}"
        assert api("POST", route + "/start", {"Detach": True, "Tty": False}) is None
        assert api("GET", route + "/json")["Running"] is True
        api("POST", route + "/start", {"Detach": True}, 409)
        for _ in range(100):
            state = api("GET", route + "/json")
            if not state["Running"]:
                assert state["ExitCode"] == 23, state
                break
            time.sleep(0.05)
        else:
            raise AssertionError("detached exec did not publish exit")
        host = run("engine", "socket")[0].strip()
        assert run("-H", host, "container", "exec", "-d", "app", "sh", "-c",
                   "echo done >/tmp/docker", cli="docker") == ("", "")
        wait_marker("/tmp/docker")
        assert run("logs", "app") == ("", "")
        run("exec", "-d", "app", "sleep", "60")
        run("stop", "-t", "1", "app")
        run("start", "app")
        assert run("exec", "app", "echo", "restarted")[0] == "restarted\n"
        run("exec", "-d", "app", "sleep", "60")
    finally:
        run("engine", "stop")
