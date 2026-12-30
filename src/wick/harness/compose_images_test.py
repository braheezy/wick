"""Offline version and live Compose build and pull acceptance."""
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
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=120,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    version = run("compose", "version", "--short").strip()
    assert run("compose", "version").strip() == "Wick Compose version v" + version
    assert json.loads(run("compose", "version", "--format=json")) == {"version": version}
    run("compose", "version", "-f", "bad", fail=True)
    (home / "compose.yaml").write_text("""
services:
  node:
    image: test/node:dev
    build: .
  node_worker:
    image: test/worker:dev
    build: .
  other:
    image: test/other:dev
    build: .
  traefik:
    image: traefik:v3.3
    depends_on: [dep]
  alias:
    image: traefik:v3.3
  dep:
    image: alpine:3.22
  disabled:
    profiles: [debug]
    image: alpine:3.21
""")
    (home / "marker").write_text("local")
    (home / "Dockerfile").write_text("FROM scratch\nCOPY marker /marker\n")
    (home / ".dockerignore").write_text("*\n!marker\n")
    stack = ("compose", "-p", "images")
    run(*stack, "pull", "unknown", fail=True)
    run(*stack, "pull", "--policy", "invalid", fail=True)
    plan = run(*stack, "--dry-run", "pull", "--ignore-buildable")
    assert plan.count("traefik:v3.3") == 1 and "alpine:3.22" in plan, plan
    assert "test/" not in plan and "alpine:3.21" not in plan
    assert not (home / ".wick").exists()
    try:
        run(*stack, "pull", "traefik")
        run("image", "inspect", "traefik:v3.3")
        run("image", "inspect", "alpine:3.22", fail=True)
        assert not run(*stack, "pull", "--policy=missing", "traefik")
        assert not run(*stack, "pull", "--include-deps", "-q", "traefik")
        run("image", "inspect", "alpine:3.22")
        assert not run(*stack, "build", "--quiet", "node", "node_worker")
        run("image", "inspect", "test/node:dev")
        run("image", "inspect", "test/worker:dev")
        run("image", "inspect", "test/other:dev", fail=True)
        assert not run(*stack, "build", "-q")
        run("image", "inspect", "test/other:dev")
        for command in (("build",), ("image", "build")):
            for flag in ("--quiet", "-q"):
                tag = "test/quiet:dev"
                result = run(*command, flag, "-t", tag, ".").strip()
                inspected, = json.loads(run("image", "inspect", tag))
                assert result == inspected["Id"], result
                for history in (("history",), ("image", "history")):
                    ids = run(*history, "-q", "--no-trunc", tag).splitlines()
                    assert ids[0] == inspected["Id"], ids
        assert not run("ps", "-aq").strip()

        # Force actual builds through startup, and keep lifecycle/guest output.
        (home / "Dockerfile").write_text("FROM alpine:3.22\nCOPY marker /marker\n")
        (home / "compose.yaml").write_text("""
services:
  app:
    image: test/quiet-start:dev
    build: .
    command: [sleep, "300"]
""")
        quiet_stack = (*stack, "--progress=plain")
        output = run(*quiet_stack, "run", "--build", "--quiet-build", "--rm", "-T",
                     "app", "cat", "/marker")
        assert "local" in output and "build app" not in output, output
        output = run(*quiet_stack, "up", "-d", "--build", "--quiet-build")
        assert "build app" not in output and "start app" in output, output
        assert run(*stack, "exec", "-T", "app", "cat", "/marker") == "local"
        output = run(*quiet_stack, "up", "-d", "--build", "--quiet-build", "--quiet-build=false")
        assert "build app" in output, output
        run(*stack, "down")
    finally:
        run("engine", "stop")
