"""Verify startup pull overrides and digest reconciliation in a disposable Wick VM."""
import json
import os
import secrets
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = Path(home, ".docker/config.json")
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=home, env=env, timeout=120,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    def image_id(image):
        return json.loads(run("image", "inspect", image))[0]["Id"]

    alpine, busybox = "alpine:latest", "busybox:1.37"
    project = Path(home, "compose.yaml")
    project.write_text(f"""services:
  app:
    image: {busybox}
    command: [sleep, '300']
    stop_grace_period: 1s
  peer:
    image: {alpine}
    command: [sleep, '300']
    stop_grace_period: 1s
  builder:
    image: {busybox}
    build: .
    profiles: [buildable]
    command: [sleep, '300']
    stop_grace_period: 1s
""")
    stack = ("compose", "-p", "pullpolicy")

    def container(service):
        return run(*stack, "ps", "-q", service)

    offline = json.loads(run(*stack, "plan", "--offline", "--format=json", "--pull=always", "app"))
    assert offline["pulls"] == [busybox] and offline["replan_after_pull"] and not offline["steps"]
    run(*stack, "up", "--pull=invalid", "app", fail=True)
    run(*stack, "run", "--rm", "--pull=invalid", "app", "true", fail=True)
    assert not Path(home, ".wick").exists()
    try:
        run(*stack, "up", "-d", "--pull=never", "app", fail=True)
        run(*stack, "run", "--rm", "-T", "--pull=never", "app", "true", fail=True)
        assert not run("images", "-q") and not run("ps", "-aq")
        # A buildable service with an explicit registry image can pull it
        # even with building disabled. There is deliberately no Dockerfile.
        run(*stack, "up", "-d", "--no-build", "--pull=missing", "builder")
        refreshed = image_id(busybox)
        run(*stack, "--profile", "buildable", "down")
        run("pull", alpine)
        original = image_id(alpine)
        run("tag", alpine, busybox)
        run(*stack, "up", "-d", "--pull=never")
        app, peer = container("app"), container("peer")
        assert app and peer
        run(*stack, "exec", "-T", "app", "test", "-f", "/etc/alpine-release")
        run(*stack, "up", "-d", "--pull=if_not_present")
        assert container("app") == app and container("peer") == peer
        assert image_id(busybox) == original
        preview = json.loads(run(*stack, "plan", "--format=json", "--pull=always", "app"))
        assert preview["pulls"] == [busybox] and preview["replan_after_pull"] and not preview["steps"]
        assert "replan after pull" in run(*stack, "up", "-d", "--dry-run", "--pull=always", "app")
        assert container("app") == app and image_id(busybox) == original
        run(*stack, "up", "-d", "--pull=always", "app")
        changed = container("app")
        assert changed and changed != app and container("peer") == peer
        assert image_id(busybox) == refreshed
        run(*stack, "exec", "-T", "app", "test", "!", "-f", "/etc/alpine-release")
        run(*stack, "up", "-d", "--pull=always", "app")
        assert container("app") == changed
        run("tag", alpine, busybox)
        run(*stack, "run", "--rm", "-T", "--no-deps", "--pull=never", "app",
            "test", "-f", "/etc/alpine-release")
        run(*stack, "run", "--rm", "-T", "--no-deps", "--pull=always", "app",
            "test", "!", "-f", "/etc/alpine-release")
        assert container("app") == changed and container("peer") == peer
        assert image_id(busybox) == refreshed
        # YAML always is applied by both startup and explicit pull.
        project.write_text(project.read_text().replace(f"image: {busybox}\n", f"image: {busybox}\n    pull_policy: always\n", 1))
        run("tag", alpine, busybox)
        run(*stack, "up", "-d", "app")
        assert container("app") == changed and image_id(busybox) == refreshed
        run("tag", alpine, busybox)
        run(*stack, "pull", "app")
        assert image_id(busybox) == refreshed
        previous = project.read_text()
        missing_tag = "alpine:wick-compat-fallback-" + secrets.token_hex(5)
        project.write_text(previous.replace(busybox, missing_tag, 1))
        run(*stack, "up", "-d", "--pull=always", "app", fail=True)
        assert container("app") == changed and container("peer") == peer
        project.write_text(previous)
        run(*stack, "down")
        assert not run("ps", "-aq")

        # A registry miss may fall back to a selected service build. An
        # explicit no-build must fail before creating a container.
        project.write_text(f"""services:
  app:
    image: {missing_tag}
    build: .
    command: [sleep, '300']
    stop_grace_period: 1s
""")
        dockerfile = Path(home, "Dockerfile")
        dockerfile.write_text("FROM alpine\nRUN echo first >/marker\n")
        Path(home, ".dockerignore").write_text("*\n!Dockerfile\n")
        run(*stack, "up", "-d", "--pull=always", "--no-build", fail=True)
        assert not run("ps", "-aq")
        run(*stack, "up", "-d", "--pull=always")
        built = container("app")
        assert built and run(*stack, "exec", "-T", "app", "cat", "/marker") == "first"
        dockerfile.write_text("FROM alpine\nRUN echo second >/marker\n")
        run(*stack, "up", "-d", "--pull=build")
        assert container("app") != built
        assert run(*stack, "exec", "-T", "app", "cat", "/marker") == "second"
        run(*stack, "down")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified Compose pull policy overrides, dry-run, registry refresh, image replacement and reuse")
