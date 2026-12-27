"""Verify a shared Docker bridge across two native projects and engine restarts."""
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
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def stack(project, *args, fail=False):
        return run("compose", "-p", project, "-f", project + ".yaml", *args, fail=fail)

    def stock(*args):
        return subprocess.check_output(["docker-compose", "-p", "third", "-f", "third.yaml", *args],
                                       cwd=tmp, env=dict(env, DOCKER_HOST=run("engine", "socket").strip()),
                                       timeout=45, text=True)

    def inspect(key, field):
        return run("network", "inspect", key, "--format={{" + field + "}}").strip()

    def fixture(project, service, command, external):
        (home / (project + ".yaml")).write_text(f"""
services:
  {service}:
    image: busybox:1.37
    command: {json.dumps(command)}
    stop_grace_period: 1s
    networks: [shared]
networks:
  shared:
    name: team-dev
    external: {json.dumps(external)}
""")

    try:
        # Exited slots retain their identity and writable root, but release
        # the implicit bridge and service name. A resume must reacquire both.
        for project in ("first", "second"):
            (home / (project + ".yaml")).write_text("""
services:
  web:
    image: busybox:1.37
    command: ["sleep", "120"]
""")
        stack("first", "up", "-d")
        run("exec", "first-web-1", "touch", "/tmp/retained")
        stack("first", "stop", "-t", "0")
        stack("second", "up", "-d")
        run("start", "first-web-1", fail=True)
        assert run("exec", "second-web-1", "hostname")
        stack("second", "stop", "-t", "0")
        stack("first", "up", "-d")
        run("exec", "first-web-1", "test", "-f", "/tmp/retained")
        for project in ("first", "second"):
            stack(project, "down", "-t", "0")
        (home / "private.yaml").write_text("""
services:
  api:
    image: busybox:1.37
    command: ["sh", "-c", "echo private >/tmp/index.html; exec httpd -f -p 8080 -h /tmp"]
    networks: [backend]
  web:
    image: busybox:1.37
    command: ["sleep", "120"]
    networks: {backend: {}}
networks:
  backend: {driver: bridge}
""")
        (home / "split.yaml").write_text("""
services:
  router: {image: busybox:1.37, command: ["sleep", "120"], networks: [front, back]}
networks:
  front: {}
  back: {}
""")
        assert set(stack("split", "config", "--networks").splitlines()) == {"front", "back"}
        stack("split", "up", "-d")
        info = json.loads(run("inspect", "split-router-1"))[0]
        assert set(info["NetworkSettings"]["Networks"]) == {"split_front", "split_back"}
        stack("split", "down", "-t", "0")
        split = home / "split.yaml"
        split.write_text(split.read_text().replace("front: {}", "front: {ipam: {config: [{subnet: 172.20.0.0/24}]}}"))
        stack("split", "up", "-d", fail=True)
        assert not stack("split", "ps", "-q").strip()
        stack("private", "up", "-d")
        try:
            stack("private", "up", "-d")
            response = stack("private", "exec", "-T", "web", "wget", "-qO-", "http://api:8080")
            assert response.strip() == "private", response
            info = json.loads(run("inspect", "private-web-1"))[0]
            assert "private_backend" in info["NetworkSettings"]["Networks"], info
        finally:
            stack("private", "down", "-t", "0")
        fixture("front", "client", ["sleep", "120"], True)
        fixture("back", "api", ["sh", "-c", "echo shared >/tmp/index.html; exec httpd -f -p 8080 -h /tmp"], False)
        stack("front", "up", "-d", fail=True)
        run("network", "create", "--driver", "overlay", "bad", fail=True)
        first = run("network", "create", "team-dev").strip()
        assert len(first) == 64
        assert inspect("team-dev", ".Id") == first
        assert inspect(first[:12], ".Name") == "team-dev"
        run("network", "rm", first)
        key = run("network", "create", "--label", "team=test", "team-dev").strip()
        assert first != key
        run("network", "create", "team-dev", fail=True)
        run("network", "create", "another", fail=True)
        run("engine", "restart")
        assert inspect("team-dev", ".Id") == key
        assert inspect(key, ".Labels.team") == "test"
        assert run("network", "ls", "--filter", "label=team=test", "--filter",
                   "name=team-dev", "--format={{.Name}}").strip() == "team-dev"
        assert not run("network", "ls", "-q", "--filter", "name=missing")
        assert "team-dev" in stack("front", "config")
        assert inspect(key, "(index .IPAM.Config 0).Subnet") == "10.74.0.0/22"
        run("run", "-d", "--network", "team-dev", "--name", "helper", "busybox:1.37", "sleep", "120")
        run("run", "--rm", "--network", key, "busybox:1.37", "true")
        stack("back", "up", "-d")
        stack("front", "up", "-d")
        assert inspect(key, "len .Containers") == "3"
        run("network", "rm", key, fail=True)
        wget = ("wget", "-qO-", "http://api:8080")
        assert run("exec", "helper", *wget).strip() == "shared"
        assert stack("front", "exec", "-T", "client", *wget).strip() == "shared"
        run("create", "--network", "team-dev", "--name", "API", "busybox:1.37", "true", fail=True)
        fixture("third", "worker", ["sleep", "120"], True)
        stock("up", "-d", "--pull", "never")
        assert run("exec", "third-worker-1", *wget).strip() == "shared"
        stock("down")
        stack("front", "down")
        assert inspect(key, "len .Containers") == "2"
        assert run("exec", "helper", *wget).strip() == "shared"
        stack("back", "down")
        run("stop", "-t", "1", "helper")
        run("network", "rm", key, fail=True)
        run("rm", "helper")
        run("network", "rm", key)
        run("engine", "restart")
        run("network", "inspect", "team-dev", fail=True)
    except Exception:
        print(run("engine", "logs")[-1200:])
        raise
    finally:
        run("engine", "stop")
