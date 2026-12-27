"""Exercise host networking with a disposable managed VM."""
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
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]

with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)

    def run(*args):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=120,
                                capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError((args, result.returncode, result.stderr))
        return result.stdout

    (home / "compose.yaml").write_text(f"""name: nettrial
services:
  web:
    image: busybox:1.37
    container_name: trialweb
    network_mode: host
    command: ["sh", "-c", "echo wick > /tmp/index.html; exec httpd -f -p {port} -h /tmp"]
""")

    def check_http():
        for _ in range(30):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
            try:
                conn.request("GET", "/")
                assert conn.getresponse().read().strip() == b"wick"
                break
            except OSError:
                time.sleep(.25)
            finally:
                conn.close()
        else:
            raise RuntimeError((run("ps", "-a"), run("logs", "trialweb")))

    try:
        with socket.socket() as busy:
            busy.bind(("127.0.0.1", port))
            busy.listen()
            run("compose", "up", "-d")
            time.sleep(1)
            assert f"127.0.0.1:{port}->" not in run("compose", "ps")
        check_http()
        assert f"127.0.0.1:{port}->" in run("compose", "ps")
        assert json.loads(run("inspect", "trialweb"))[0]["HostConfig"]["NetworkMode"] == "host"
        assert "wick" in run("run", "--rm", "--network", "host", "busybox:1.37",
                             "wget", "-qO-", f"http://127.0.0.1:{port}/")
        run("stop", "trialweb")
        with socket.socket() as sock:
            assert sock.connect_ex(("127.0.0.1", port)) != 0
        run("start", "trialweb")
        check_http()
        run("compose", "down")
        with socket.socket() as sock:
            assert sock.connect_ex(("127.0.0.1", port)) != 0
        print("Host networking passed")
    except Exception:
        for log in (home / ".wick").glob("*.log"):
            print(log.read_text(errors="replace")[-900:])
        raise
    finally:
        run("engine", "stop")
