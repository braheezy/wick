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
        (home / "sidecars.yaml").write_text("""
services:
  web:
    image: busybox:1.37
    command: ["sh", "-c", "echo joined >/tmp/index.html; exec httpd -f -p 127.0.0.1:8080 -h /tmp"]
  probe:
    image: busybox:1.37
    network_mode: service:web
    command: ["sleep", "120"]
""")
        stack("sidecars", "up", "-d")
        probe = "sidecars-probe-1"
        web = "sidecars-web-1"
        owner_id = json.loads(run("inspect", web))[0]["Id"]
        details = json.loads(run("inspect", probe))[0]["HostConfig"]
        assert details["NetworkMode"] == "container:" + owner_id, details
        assert not details.get("PidMode"), details
        assert run("exec", probe, "wget", "-qO-", "http://127.0.0.1:8080/").strip() == "joined"
        run("exec", probe, "test", "!", "-f", "/tmp/index.html")
        run("stop", "-t", "0", web)
        run("wait", probe)
        stack("sidecars", "down", "-t", "0")
        (home / "private.yaml").write_text("""
services:
  api:
    image: busybox:1.37
    command: ["sh", "-c", "echo private >/tmp/index.html; exec httpd -f -p 8080 -h /tmp"]
    networks: [backend]
  web:
    image: busybox:1.37
    command: ["sleep", "120"]
    links: [api:backend-api]
    networks: {backend: {}}
networks:
  backend: {driver: bridge}
""")
        (home / "split.yaml").write_text("""
services:
  router: {image: busybox:1.37, command: ["sleep", "120"], networks: [front, back]}
networks:
  front: {}
  back: {attachable: true, internal: true}
""")
        assert set(stack("split", "config", "--networks").splitlines()) == {"front", "back"}
        stack("split", "up", "-d")
        info = json.loads(run("inspect", "split-router-1"))[0]
        assert set(info["NetworkSettings"]["Networks"]) == {"split_front", "split_back"}
        backend = info["NetworkSettings"]["Networks"]["split_back"]
        network = json.loads(run("network", "inspect", "split_back"))[0]
        assert network["Attachable"] and network["Internal"], network
        assert backend["NetworkID"] == network["Id"]
        run("run", "--rm", "--network", "split_front", "busybox:1.37", "true", fail=True)
        run("run", "-d", "--network", network["Id"], "--name", "debug", "--network-alias", "tester",
            "busybox:1.37", "sleep", "120")
        assert backend["IPAddress"] in run("exec", "debug", "nslookup", "router")
        assert "default" not in run("exec", "debug", "ip", "route")
        stack("split", "exec", "-T", "router", "nslookup", "tester")
        stack("split", "up", "-d", "--remove-orphans")
        stack("split", "down", "-t", "0", "--remove-orphans")
        run("exec", "debug", "true")
        run("rm", "-f", "debug")
        run("network", "inspect", "split_back", fail=True)
        split = home / "split.yaml"
        original = split.read_text()
        split.write_text(original.replace("front: {}", """front:
    attachable: true
    driver_opts: {com.docker.network.bridge.host_binding_ipv4: 127.0.0.1}"""))
        stack("split", "up", "-d")
        run("run", "-d", "--network", "split_front", "--name", "bindtest",
            "-p", "8080", "-p", "0.0.0.0::8081", "busybox:1.37", "sleep", "120")
        try:
            ports = json.loads(run("inspect", "bindtest"))[0]["NetworkSettings"]["Ports"]
            assert ports["8080/tcp"][0]["HostIp"] == "127.0.0.1", ports
            assert ports["8081/tcp"][0]["HostIp"] == "0.0.0.0", ports
        finally:
            run("rm", "-f", "bindtest")
            stack("split", "down", "-t", "0")
        split.write_text(original)
        split.write_text(split.read_text().replace("front: {}", "front: {ipam: {config: [{subnet: 172.20.0.0/24}]}}"))
        stack("split", "up", "-d", fail=True)
        assert not stack("split", "ps", "-q").strip()
        stack("private", "up", "-d")
        try:
            stack("private", "up", "-d")
            response = stack("private", "exec", "-T", "web", "wget", "-qO-", "http://api:8080")
            assert response.strip() == "private", response
            linked = ("wget", "-qO-", "http://backend-api:8080")
            assert stack("private", "exec", "-T", "web", *linked).strip() == "private"
            stack("private", "exec", "-T", "api", *linked, fail=True)
            numbered = ("wget", "-qO-", "http://api-1:8080")
            assert stack("private", "exec", "-T", "web", *numbered).strip() == "private"
            stack("private", "exec", "-T", "api", *numbered, fail=True)
            info = json.loads(run("inspect", "private-web-1"))[0]
            assert "private_backend" in info["NetworkSettings"]["Networks"], info
        finally:
            stack("private", "down", "-t", "0")
        fixture("front", "client", ["sleep", "120"], True)
        fixture("back", "api", ["sh", "-c", "echo shared >/tmp/index.html; exec httpd -f -p 8080 -h /tmp"], False)
        front = home / "front.yaml"
        front.write_text(front.read_text().replace("    networks: [shared]", "    external_links: [back-api-1:upstream]\n    networks: [shared]"))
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
        linked = ("wget", "-qO-", "http://upstream:8080")
        assert stack("front", "exec", "-T", "client", *linked).strip() == "shared"
        run("exec", "helper", *linked, fail=True)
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
