"""Run against an installed signed Wick runtime in a disposable home."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    def run(*args):
        return subprocess.check_output([binary, *args], cwd=home, env=env,
                                       text=True, timeout=120)
    def stack(*args):
        return run("compose", "-p", "ready", *args)

    config = Path(home, "docker-compose.yaml")
    config.write_text("""x-web-common: &web-common
  image: alpine
  command: ["sleep", "300"]
  stop_grace_period: 1s
services:
  web:
    <<: *web-common
    healthcheck:
      test: ["CMD", "true"]
      interval: 1s
      timeout: 1s
  db:
    <<: *web-common
    profiles: ["db"]
""")
    try:
        stack("config","-q")
        assert "Hello from Docker!" in run("run", "--rm", "hello-world")
        run("pull","alpine")
        run("run", "-d", "--name", "probe", "alpine", "sleep", "300")
        run("stop", "-t", "1", "probe")
        run("start", "probe")
        run("rm", "-f", "probe")
        run("create", "--name", "unused", "alpine", "true")
        run("rm", "unused")
        assert run("version","--format","{{.Server.Version}}").strip() == run("compose", "version", "--short").strip()
        run("info")
        run("image","inspect","alpine")
        run("volume","create","data")
        run("volume","inspect","data")
        stack("up","--wait","web")
        original = stack("ps","-q","web").strip()
        assert original
        run("ps")
        assert "web" in run("ps","-a","--filter","status=running")
        assert "web" not in run("ps","-a","--filter","status=exited")
        run("ps","-a","--format","{{.ID}}")
        run("inspect", original)
        assert run("inspect","-f","{{.State.Running}}",original).strip()=="true"
        assert run("exec",original,"echo","ok").strip()=="ok"
        assert run("exec","-e","DB_PASS=test",original,"printenv","DB_PASS").strip()=="test"
        run("logs",original)
        stack("up","--detach")
        stack("up","-d")
        stack("ps","--format","json")
        stack("exec","-T","web","sh","-c","true")
        stack("run","--rm","--no-deps","-T","web","true")
        config.write_text(config.read_text().replace("300", "301"))
        stack("up","-d","--no-recreate")
        assert stack("ps","-q","web").strip() == original
        stack("up","-d","--force-recreate","--no-build","--wait","web")
        assert stack("ps","-q","web").strip() not in ("", original)
        stack("--profile","db","up","-d","--wait")
        assert stack("--profile","db","ps","--status","running","-q","db").strip()
        stack("--profile","db","stop","db")
        stack("restart","web")
        stack("ps")
        stack("logs","web")
        stack("logs","--tail=20","web")
        stack("--profile","db","down")
    finally:
        run("engine","stop")
