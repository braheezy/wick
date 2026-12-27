"""Check s6 initialization with a live bind in a disposable managed VM."""
import http.client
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

    media = home / "media"
    media.mkdir()
    marker = media / "marker"
    marker.write_text("untouched")
    before = marker.stat()
    (home / "compose.yaml").write_text("""name: plextrial
services:
  web:
    image: linuxserver/plex
    container_name: plextrial
    network_mode: host
    environment: [VERSION=docker]
    volumes: ["./media:/media"]
""")
    try:
        run("compose", "up", "-d")
        for _ in range(60):
            conn = http.client.HTTPConnection("127.0.0.1", 32400, timeout=2)
            try:
                conn.request("GET", "/identity")
                response = conn.getresponse()
                if response.status == 200 and b"MediaContainer" in response.read():
                    break
            except OSError:
                pass
            finally:
                conn.close()
            time.sleep(1)
        else:
            raise RuntimeError(run("compose", "ps"))
        status = run("exec", "plextrial", "cat", "/proc/1/status")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        assert fields["NoNewPrivs"].strip() == "1"
        assert int(fields["CapBnd"], 16) & ~0x1eb == 0
        run("exec", "plextrial", "sh", "-c", "test -f /media/marker && ! chown 123:123 /media/marker")
        assert marker.stat().st_uid == before.st_uid and marker.stat().st_gid == before.st_gid
        print("Plex identity and live bind checks passed")
    except Exception:
        print(run("logs", "plextrial")[-1600:])
        raise
    finally:
        run("engine", "stop")
