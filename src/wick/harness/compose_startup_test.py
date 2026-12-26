"""Cold dependent DNS lookup with warm client and independent mounted images."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    (home / "compose.yaml").write_text("""
services:
  one:
    image: debian:bookworm-slim
    command: sleep 120
    volumes: [first:/data]
  two:
    image: ubuntu:24.04
    command: sleep 120
    volumes: [second:/data]
  client:
    image: busybox:1.37
    depends_on: [one, two]
    command: ["sh", "-c", "nslookup one && nslookup two && echo ready"]
volumes:
  first:
  second:
""")
    try:
        run("run", "--rm", "busybox:1.37", "true")
        run("compose", "-p", "trial", "up", "-d", "--progress=plain")
        run("wait", "trial-client-1")
        output = run("logs", "trial-client-1")
        assert "ready" in output, output
        run("compose", "-p", "trial", "down", "-v")
    finally:
        run("engine", "stop")
