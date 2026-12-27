"""Verify extraction overlaps a health gate without creating the dependent."""
import json
import time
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
  db:
    image: busybox:1.37
    command: sleep 120
    healthcheck:
      test: [CMD, test, -f, /tmp/ready]
      interval: 300ms
      retries: 100
  app:
    image: alpine:latest
    depends_on: {db: {condition: service_healthy}}
    command: sleep 120
    volumes: [data:/data]
  peer:
    image: alpine:latest
    depends_on: {db: {condition: service_healthy}}
    command: sleep 120
volumes:
  data:
""")
    compose = ["compose", "-p", "trial"]
    try:
        run(*compose, "pull")
        run("run", "--rm", "busybox:1.37", "true")
        output = home / "events"
        with output.open("w") as events:
            proc = subprocess.Popen([binary, *compose, "up", "-d", "--progress=json"],
                                    cwd=tmp, env=env, stdout=events, stderr=subprocess.PIPE, text=True)
            try:
                for _ in range(150):
                    if proc.poll() is not None:
                        raise AssertionError((proc.stderr.read(), output.read_text()[-1500:]))
                    stream = output.read_text()
                    if '"prepare"' in stream and '"healthy"' in stream:
                        break
                    time.sleep(.1)
                else:
                    raise AssertionError(stream[-2000:] + run("engine", "logs")[-1400:])
                listing = run("ps", "-a")
                assert "trial-db-1" in listing and "trial-app" not in listing and "trial-peer" not in listing, listing
                assert "trial_data" not in run("volume", "ls")
                run("exec", "trial-db-1", "touch", "/tmp/ready")
                _, errors = proc.communicate(timeout=20)
                assert proc.returncode == 0, errors
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
        rows = [json.loads(line) for line in output.read_text().splitlines()]
        steps = [(e["action"], e["phase"], e["name"]) for e in rows]
        ready = steps.index(("healthy", "completed", "db"))
        assert steps.index(("prepare", "completed", "app")) < ready < steps.index(("create", "started", "app")), steps
        assert sum(e["action"] == "extract" and e["name"] in ("app", "peer") and
                   e["current"] == e["total"] > 0 for e in rows) == 1, steps
        run(*compose, "down", "-v")
        config = home / "compose.yaml"
        config.write_text(config.read_text().replace("test, -f, /tmp/ready", "true"))
        serial = run(*compose, "--parallel", "1", "up", "-d", "--progress=json")
        assert all(json.loads(line)["action"] != "prepare" for line in serial.splitlines()), serial
        run(*compose, "down", "-v")
    finally:
        run("engine", "stop")
