"""Verify native multi-bridge DNS, routing and isolation in a disposable Wick VM."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    (home / "compose.yaml").write_text("""
services:
  app:
    image: busybox:1.37
    command: ["sh", "-c", "echo ready >/tmp/index.html && exec httpd -f -h /tmp -p 8080"]
    networks: [cache, storage]
  redis:
    image: busybox:1.37
    command: ["sh", "-c", "echo ready >/tmp/index.html && exec httpd -f -h /tmp -p 8080"]
    networks: [cache]
  db:
    image: busybox:1.37
    command: ["sh", "-c", "echo ready >/tmp/index.html && exec httpd -f -h /tmp -p 8080"]
    networks: [storage]
networks:
  cache:
  storage:
""")

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=50,
                                input="", capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def compose(*args):
        return run("compose", "-p", "trial", *args)

    def execute(service, *args, fail=False):
        return run("exec", f"trial-{service}-1", *args, fail=fail)

    try:
        run("engine", "start")
        run("pull", "busybox:1.37")
        print(compose("up", "-d"))
        app = json.loads(run("inspect", "trial-app-1"))[0]["NetworkSettings"]["Networks"]
        assert set(app) == {"trial_cache", "trial_storage"}, app
        for peer, network in [("redis", "cache"), ("db", "storage")]:
            address = app["trial_" + network]["IPAddress"]
            assert address in execute(peer, "nslookup", "app")
            assert "ready" in execute(peer, "wget", "-T", "3", "-qO-", "http://app:8080/")
            assert "ready" in execute("app", "wget", "-T", "3", "-qO-", f"http://{peer}:8080/")
        for source, target in [("redis", "db"), ("db", "redis")]:
            execute(source, "nslookup", target, fail=True)
            nets = json.loads(run("inspect", f"trial-{target}-1"))[0]["NetworkSettings"]["Networks"]
            ip = next(iter(nets.values()))["IPAddress"]
            execute(source, "wget", "-T", "3", "-qO-", f"http://{ip}:8080/", fail=True)
        compose("up", "-d")
        compose("down")
    except Exception:
        print(run("engine", "logs")[-1000:])
        raise
    finally:
        run("engine", "stop")
