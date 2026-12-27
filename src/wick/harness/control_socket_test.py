"""Check the engine socket and Portainer in a disposable managed VM."""
import http.client
import json
import re
import secrets
import socket
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)

    def run(*args):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=120,
                                capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError((args, result.returncode, result.stderr))
        return result.stdout + result.stderr

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    (home / "compose.yaml").write_text(f"""name: sockettrial
services:
  portainer:
    image: portainer/portainer-ce:alpine
    container_name: portainer
    command: -H unix:///var/run/docker.sock
    ports: ["127.0.0.1:{port}:9000"]
    volumes:
      - "/var/run/docker.sock:/var/run/docker.sock"
      - "portainer_data:/data"
    restart: always
volumes:
  portainer_data:
""")
    path = "/var/run/docker.sock"

    def api(route, *args):
        return run("exec", "client", "curl", "-fsS", "--max-time", "12",
                   "--unix-socket", path, *args, "http://localhost" + route)

    def portainer(route, payload=None, token=None):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
        headers = {"Content-Type": "application/json"}
        if route == "users/admin/init":
            logs = re.sub(r"\x1b\[[0-9;]*m", "", run("logs", "portainer"))
            match = re.search(r"(?i)(?:setup[-_ ]?token|token)[ :=]+([a-z0-9._-]{8,})", logs)
            if match:
                headers["X-Setup-Token"] = match.group(1)
        if token:
            headers["Authorization"] = "Bearer " + token
        try:
            conn.request("POST" if payload else "GET", "/api/" + route,
                         json.dumps(payload) if payload else None, headers)
            response = conn.getresponse()
            body = response.read()
            if not 200 <= response.status < 300:
                raise RuntimeError((route, response.status, body[:240]))
            return json.loads(body)
        finally:
            conn.close()

    try:
        run("compose", "up", "-d")
        for _ in range(30):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            try:
                conn.request("GET", "/api/system/status")
                response = conn.getresponse()
                if response.status == 200 and b"Version" in response.read():
                    break
            except OSError:
                pass
            finally:
                conn.close()
            time.sleep(1)
        else:
            raise RuntimeError(run("compose", "ps"))
        print("Portainer started", flush=True)
        run("run", "-d", "--name", "client", "-v", f"{path}:{path}",
            "--entrypoint", "sleep", "curlimages/curl:latest", "300")
        assert "200 OK" in api("/_ping", "-i")
        assert "portainer" in api("/containers/json")
        print("Cross-project read passed", flush=True)
        credentials = {"Username": "admin", "Password": secrets.token_hex(20)}
        portainer("users/admin/init", credentials)
        token = portainer("auth", credentials)["jwt"]
        endpoints = portainer("endpoints", token=token)
        assert endpoints, "Portainer failed to register its local endpoint"
        prefix = f"endpoints/{endpoints[0]['Id']}/docker/"
        rows = portainer(prefix + "containers/json", token=token)
        assert any("/client" in row["Names"] for row in rows)
        print("Portainer discovered the client", flush=True)
        api("/containers/portainer/stop?t=3", "-X", "POST")
        assert "portainer" not in api("/containers/json")
        api("/containers/portainer/start", "-X", "POST")
        assert "portainer" in api("/containers/json")
        run("stop", "client")
        run("start", "client")
        assert "200 OK" in api("/_ping", "-i")
        print("Stop, start and socket remount passed")
    except Exception:
        for log in (home / ".wick").glob("*.log"):
            print(log.read_text(errors="replace")[-300:])
        print(run("compose", "ps"))
        raise
    finally:
        run("engine", "stop")
