"""Check image group zero and failed Compose startup in a disposable managed VM."""
import http.client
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
    (home / "compose.yaml").write_text(f"""name: pgtrial
services:
  pgadmin:
    image: dpage/pgadmin4:latest
    container_name: pgadmin
    environment:
      PGADMIN_LISTEN_ADDRESS: "0.0.0.0"
      PGADMIN_LISTEN_PORT: "80"
      PGADMIN_DEFAULT_EMAIL: admin@example.com
      PGADMIN_DEFAULT_PASSWORD: {secrets.token_hex(16)}
    ports: ["127.0.0.1:{port}:80"]
  invalid:
    image: dpage/pgadmin4:latest
    user: missing_wick_user
""")
    try:
        run("compose", "up", "pgadmin", "-d")
        for _ in range(60):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            try:
                conn.request("GET", "/misc/ping")
                reply = conn.getresponse()
                if reply.status == 200 and reply.read().strip() == b"PING":
                    break
            except OSError:
                pass
            finally:
                conn.close()
            time.sleep(1)
        else:
            raise RuntimeError(run("compose", "ps", "-a"))
        assert run("exec", "pgadmin", "id", "-u").strip() == "5050"
        assert run("exec", "pgadmin", "id", "-g").strip() == "0"
        print("pgAdmin ping and non-root identity passed")
        try:
            run("compose", "up", "invalid", "-d")
        except RuntimeError as exc:
            assert "before the container command" in str(exc), exc
        else:
            raise AssertionError("Compose reported success for a missing user")
        assert "user not found" in run("compose", "logs", "invalid")
        print("Failed startup and logs passed")
    except Exception:
        print(run("compose", "logs", "pgadmin")[-900:])
        raise
    finally:
        run("engine", "stop")
