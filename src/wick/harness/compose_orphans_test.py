"""Compose v5.8.1 project ownership, profiles and orphan removal."""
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

    base = home / "docker-compose.yml"
    override = home / "override.yaml"
    base.write_text("""
x-common: &common-volumes
  image: busybox:1.37
  command: ["sleep", "180"]
  stop_grace_period: 1s
services:
  foo:
    <<: *common-volumes
    profiles: [foo]
    restart: unless-stopped
    secrets: [token]
  stable:
    <<: *common-volumes
    restart: "no"
secrets:
  token:
    file: token
""")
    (home / "token").write_text("fixture")
    override.write_text("""
services:
  foo:
    environment: {MODE: override}
  worker:
    image: busybox:1.37
    command: ["sleep", "180"]
    stop_grace_period: 1s
    restart: on-failure:10
  finished:
    image: busybox:1.37
    command: ["true"]
""")
    stack = ("compose", "-p", "cleanup")
    combined = (*stack, "--profile", "foo", "-f", base, "-f", override)

    def identity(service):
        return run("inspect", "--format={{.Id}}", "cleanup-" + service + "-1").strip()

    try:
        run(*stack, "--profile", "foo", "up", "-d", "foo")
        first = identity("foo")
        run(*combined, "up", "-d", "--force-recreate")
        assert first != identity("foo")
        assert run(*combined, "exec", "-T", "foo", "cat", "/run/secrets/token") == "fixture"
        assert run(*combined, "exec", "-T", "foo", "printenv", "MODE").strip() == "override"
        foo, stable, worker = map(identity, ("foo", "stable", "worker"))
        run(*combined, "up", "-d", "--remove-orphans", "worker")
        assert identity("stable") == stable and identity("foo") == foo
        run(*stack, "up", "-d")
        assert identity("worker") == worker
        listing = (*stack, "-f", base, "ps")
        assert set(run(*listing, "-aq").splitlines()) == {foo, stable, worker, identity("finished")}
        assert set(run(*listing, "--orphans", "-q").splitlines()) == {foo, stable, worker}
        assert run(*listing, "--orphans=false", "-aq").strip() == stable
        assert run(*listing, "--orphans", "-q", "stable").strip() == stable
        assert set(run(*stack, "--profile", "foo", "-f", base, "ps",
                       "--orphans=false", "-aq").splitlines()) == {foo, stable}
        preview = run(*stack, "--dry-run", "up", "-d", "--remove-orphans")
        assert "remove worker" in preview and "remove finished" in preview, preview
        assert "remove foo" not in preview and identity("worker") == worker
        # A detached live run is part of the application and survives startup
        # cleanup. Exited one-offs and removed services are reclaimed together.
        live = run(*stack, "run", "-d", "--no-deps", "stable", "sleep", "180").strip()
        done = run(*stack, "run", "-d", "--no-deps", "stable", "true").strip()
        run("wait", done)
        run(*stack, "run", "--rm", "--no-deps", "--remove-orphans=false", "stable", "true")
        assert identity("worker") == worker
        assert run("inspect", done)
        run(*stack, "run", "--rm", "--no-deps", "--remove-orphans", "stable", "true")
        run("inspect", done, fail=True)
        assert run("inspect", "-f", "{{.State.Running}}", live).strip() == "true"
        for service in ("worker", "finished"):
            run("inspect", "cleanup-" + service + "-1", fail=True)
        run(*combined, "up", "-d", "worker")
        run(*stack, "up", "-d", "--remove-orphans")
        assert run("inspect", "-f", "{{.State.Running}}", live).strip() == "true"
        for service in ("worker", "finished"):
            run("inspect", "cleanup-" + service + "-1", fail=True)
        assert identity("foo") == foo and identity("stable") == stable
        run(*combined, "up", "-d", "worker")
        run(*stack, "down", "--remove-orphans=false", "stable")
        assert run("inspect", "-f", "{{.State.Running}}", live).strip() == "true"
        assert identity("worker")
        run(*stack, "down", "--remove-orphans")
        run("inspect", live, fail=True)
        assert identity("foo") == foo
        run("inspect", "cleanup-worker-1", fail=True)
        run(*stack, "--profile", "foo", "down")
    finally:
        run("engine", "stop")
