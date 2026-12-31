"""Exercise project-scoped lifecycle requests without starting a VM."""
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import IDENTITY, reply, request, snapshot


def reference_validation(binary, home, listener, env):
    client = [binary, "compose", "-p", "demo"]
    for key, value in (("links", ["db:bad+alias"]), ("external_links", ["a:b:c"]),
                       ("volumes_from", ["db:ro:z"]), ("uts", "service:db")):
        app = {"image": "alpine", key: value}
        project = dict(services=dict(app=app, db=dict(image="alpine")))
        (home / "compose.yaml").write_text(json.dumps(project))
        config = subprocess.check_output(client + ["config", "--format=json"], cwd=home, env=env, timeout=5)
        assert json.loads(config)["services"]["app"][key] == value
        for command in (["create"], ["up", "-d"], ["run", "app", "true"]):
            result = subprocess.run(client + command, cwd=home, env=env, capture_output=True, timeout=5)
            assert result.returncode == 1 and f"services.app.{key}".encode() in result.stderr, result
            assert not select.select([listener], [], [], 0)[0], (key, command)


def exercise(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    reference_validation(binary, home, listener, env)
    (home / "compose.yaml").write_text("""services:
  web: {image: alpine, stop_grace_period: 3s}
  db: {image: alpine}
""")
    state = snapshot()
    web = state["containers"][0]
    db = dict(web, name="demo-db-1", id="b" * 64, owner=dict(web["owner"], service="db"))
    other = dict(web, name="other-web-1", id="c" * 64, owner=dict(web["owner"], project="other"))
    stale = dict(web, name="demo-stale-1", id="d" * 64, owner=dict(web["owner"], service="stale"))
    state["containers"] = [web, db, other, stale]
    base = "/v1.52/containers/"
    route = "/v1.52/wick/compose/v1"

    def send_state():
        conn, _ = request(listener, "GET", route)
        reply(conn, "200 OK", json.dumps(state).encode())

    def invoke(*args, actions=(), inspect=(), stdin=b"", code=0, wait=(), named=True, unhealthy=False):
        project = ["-p", "demo"] if named else []
        cmd = [binary, "compose", *project, "--parallel=1", *args]
        with subprocess.Popen(cmd, cwd=home, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                send_state()
                for row, text in inspect:
                    conn, _ = request(listener, "GET", base + row["id"] + "/json")
                    labels = {"com.docker.compose.depends_on": text}
                    reply(conn, "200 OK", json.dumps(dict(Id=row["id"], Config=dict(Labels=labels))).encode())
                proc.stdin.write(stdin)
                proc.stdin.close()
                proc.stdin = None
                pending = []
                for row in wait:
                    conn, _ = request(listener, "POST", base + row["id"] + "/wait?condition=not-running")
                    conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
                    pending.append(conn)
                for conn in reversed(pending):
                    with conn:
                        conn.sendall(b'{"StatusCode":7}\n')
                if "--down-project" in args:
                    for row in wait:
                        row["state"] = "exited"
                    send_state()
                for row, suffix in actions:
                    if suffix.startswith("depends="):
                        conn, _ = request(listener, "GET", base + row["id"] + "/json")
                        labels = {"com.docker.compose.depends_on": suffix[8:]}
                        reply(conn, "200 OK", json.dumps(dict(Id=row["id"], Config=dict(Labels=labels))).encode())
                        continue
                    if suffix in ("running", "stopped", "gone"):
                        conn, _ = request(listener, "GET", base + row["id"] + "/json")
                        if suffix == "gone":
                            reply(conn, "404 Not Found", b'{"message":"gone"}')
                        else:
                            reply(conn, "200 OK", json.dumps(dict(State=dict(Running=suffix == "running"))).encode())
                        continue
                    method = "DELETE" if suffix in ("", "?v=1") else "POST"
                    conn, _ = request(listener, method, base + row["id"] + suffix)
                    if suffix == "/stop" and row is stale:
                        reply(conn, "304 Not Modified")
                    elif suffix == "" and row is stale:
                        reply(conn, "404 Not Found", b'{"message":"gone"}')
                    elif unhealthy and suffix == "/wick-health":
                        reply(conn, "409 Conflict", b'{"message":"unhealthy"}')
                    else:
                        reply(conn, "204 No Content")
                stdout, stderr = proc.communicate(timeout=4)
                assert proc.returncode == code, (args, stdout, stderr)
                if args[0] == "kill" and not actions and not code and "--dry-run" not in args:
                    assert b"No container to kill" in stderr, stderr
                assert not select.select([listener], [], [], 0)[0], args
                return stdout
            finally:
                if proc.poll() is None:
                    proc.kill()

    for names in ([], ["web", "db"], ["db", "db"]):
        result = subprocess.run([binary, "compose", "logs", "--index=1", *names],
                                cwd=home, env=env, capture_output=True, timeout=4)
        assert result.returncode and not select.select([listener], [], [], 0)[0], result
    invoke("logs", "--index=0", "w*")
    invoke("logs", "--index", "-1", "w*")
    invoke("logs", "--index=100000", "web")
    invoke("top", "missing*")
    invoke("images", "missing*")
    invoke("restart", "w*b", actions=[(web, "/restart")])
    invoke("stop", "w*", "db", actions=[(db, "/stop?t=10")])
    invoke("kill", "w*")
    assert not invoke("ps", "-q", "w*")
    invoke("pause", "?b")
    invoke("pause", "web", actions=[(web, "/pause")])
    web["paused"] = True
    invoke("unpause", actions=[(web, "/unpause")])
    assert b"paused" in invoke("ps", "--status=paused")
    web["paused"] = False
    assert b"demo-web-1" in invoke("kill", "web", "--dry-run")
    invoke("kill", "-s", "TERM", "web", actions=[(web, "/kill?signal=15")])
    invoke("kill", "--remove-orphans", actions=[(r, "/kill?signal=9") for r in (web, db, stale)])
    (home / ".env").write_text("COMPOSE_REMOVE_ORPHANS=true\nCOMPOSE_IGNORE_ORPHANS=true\n")
    invoke("kill", actions=[(r, "/kill?signal=9") for r in (web, db, stale)])
    invoke("kill", "db", actions=[(db, "/kill?signal=9")])
    invoke("kill", "--remove-orphans", "--remove-orphans=false", actions=[(r, "/kill?signal=9") for r in (web, db)])
    env["COMPOSE_REMOVE_ORPHANS"] = "false"
    invoke("kill", actions=[(r, "/kill?signal=9") for r in (web, db)])
    del env["COMPOSE_REMOVE_ORPHANS"]
    (home / ".env").unlink()
    project = home / "compose.yaml"
    source = project.read_text()
    project.write_text(source + "  stale: {image: alpine, profiles: [debug]}\n")
    invoke("kill", actions=[(r, "/kill?signal=9") for r in (web, db)])
    invoke("kill", "--remove-orphans", actions=[(r, "/kill?signal=9") for r in (web, db, stale)])
    project.write_text(source)
    for args in (["wait", "--dry-run"], ["--dry-run", "wait", "--down-project"]):
        result = subprocess.run([binary, "compose", "-p", "demo", *args], cwd=home, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode and b"wait is not supported in dry-run mode" in result.stderr, result
        assert not select.select([listener], [], [], 0)[0]
    once = dict(web, name="demo-web-run-test-1", id="f" * 64,
                owner=dict(web["owner"], service="web-run-test", one_off_service="web"))
    state["containers"].append(once)
    invoke("wait", "web", wait=[web, once], code=7)
    once["state"] = "exited"
    invoke("rm", "-af", "web", actions=[(web, "running")])
    assert invoke("rm", "--dry-run", "-s", "web") == b"stop demo-web-1\nrm demo-web-1\n"
    state["containers"].remove(once)
    invoke("rm", "-f", "web", actions=[(web, "gone")])
    invoke("rm", "-f", "web", actions=[(web, "stopped"), (web, "")])
    invoke("rm", "-sv", "web", stdin=b"n\n", actions=[(web, "/stop?t=3"), (web, "stopped")])
    invoke("rm", "-sv", "web", stdin=b"y\n", actions=[(web, "/stop?t=3"), (web, "stopped"), (web, "?v=1")])
    db.update(state="exited", resumable=True)
    invoke("start", "d?", actions=[(db, "/start")])
    del db["resumable"]
    invoke("kill", "db")
    assert invoke("rm", "-f", actions=[(web, "running"), (db, "stopped"), (db, "")]) == b"Going to remove demo-db-1\n"
    db["state"] = "created"
    assert b"exited with status code 0" in invoke("wait", "db")
    db["state"] = "exited"
    invoke("--dry-run", "wait", "--dry-run=false", "db", wait=[db], code=7)
    invoke("wait", wait=[web, stale], code=7)
    db["state"] = "running"
    out = invoke("wait", "web", "db", "--down-project", wait=[web, db], code=7,
                 actions=[(stale, "/stop"), (stale, ""), (db, ""), (web, "")])
    assert out.count(b"exited with status code 7") == 2 and IDENTITY.encode() in out

    # Rebuild the teardown graph from the full post-wait project. Stale
    # has no YAML entry. A label-only record must never be deleted.
    web["state"] = db["state"] = "running"
    web["has_dependencies"] = db["has_dependencies"] = True
    once["state"] = "running"
    foreign = dict(web, id="9" * 64, name="demo-foreign-1", owner=None,
                   external=dict(web["owner"], service="foreign"))
    state["containers"].extend([once, foreign])
    invoke("wait", "db", "--down-project", wait=[db], code=7, actions=[
        (web, "depends=db:service_started:false"), (db, "depends=stale:service_started:false"),
        (web, "/stop"), (web, ""), (once, "/stop"), (once, ""),
        (db, ""), (stale, "/stop"), (stale, "")])
    state["containers"].remove(once)
    state["containers"].remove(foreign)
    del web["has_dependencies"], db["has_dependencies"]
    stale["has_dependencies"] = True
    invoke("wait", "db", "--down-project", wait=[db], code=7, actions=[
        (stale, "gone"), (stale, "/stop"), (stale, ""), (db, ""), (web, "/stop"), (web, "")])
    del stale["has_dependencies"]

    # Namespace dependencies precede volumes_from regardless of YAML order.
    # An explicit edge retains its restart setting across file boundaries.
    web["state"] = db["state"] = "running"
    project = home / "compose.yaml"
    for field in ("pid", "ipc", "network_mode"):
        project.write_text(f"""services:
  db: {{image: alpine, ipc: shareable}}
  web: {{image: alpine, volumes_from: [db:ro]}}
---
services:
  web: {{{field}: service:db}}
""")
        invoke("restart", "db", actions=[(db, "/restart"), (web, "/restart")])
        invoke("restart", "--no-deps", "db", actions=[(db, "/restart")])
        project.write_text(project.read_text() + "---\nservices: {web: {depends_on: [db]}}\n")
        invoke("restart", "db", actions=[(db, "/restart")])

    # No YAML. A different project's service and externally labeled containers
    # must never become mutation targets, even with the same service name.
    (home / "compose.yaml").unlink()
    web["state"] = db["state"] = "running"
    external = dict(web, id="e" * 64, name="demo-vendor-1", owner=None,
                    external=dict(web["owner"], service="vendor"))
    state["containers"].append(external)
    web["has_dependencies"] = True
    edges = [(web, "db:service_healthy:true,vendor:service_started:false")]
    invoke("down", "db", inspect=[(web, "db:service_started:false")],
           actions=[(web, "/stop"), (web, ""), (db, "/stop"), (db, "")])
    invoke("restart", "db", inspect=edges, actions=[(db, "/restart"), (db, "/wick-health"), (web, "/restart")])
    invoke("restart", "--no-deps", "d?", inspect=edges, actions=[(db, "/restart")])
    invoke("restart", "--no-deps", "db", inspect=edges, actions=[(db, "/restart")])
    invoke("stop", "db", "web", inspect=edges, actions=[(web, "/stop"), (db, "/stop")])
    invoke("rm", "-sf", "db", "web", inspect=edges,
           actions=[(web, "/stop"), (db, "/stop"), (web, "stopped"), (db, "stopped"), (web, ""), (db, "")])
    invoke("restart", "db", inspect=[(web, "invalid")], code=1)
    web.update(state="exited", resumable=True)
    db.update(state="exited", resumable=True)
    invoke("start", "web", inspect=edges, actions=[(db, "/start"), (db, "/wick-health"), (web, "/start")])
    web["optional_dependencies"] = [1, 0, 0, 0]
    invoke("start", "web", inspect=edges, unhealthy=True,
           actions=[(db, "/start"), (db, "/wick-health"), (web, "/start")])
    web["optional_dependencies"] = [4, 0, 0, 0]
    invoke("start", "web", inspect=edges, code=1)
    del web["optional_dependencies"]
    web["state"] = db["state"] = "running"
    del web["has_dependencies"]
    assert invoke("ps", "web", "-q") == (web["id"] + "\n").encode()
    assert set(invoke("ps", "--services").splitlines()) == {b"web", b"db", b"stale", b"vendor"}
    invoke("pause", actions=[(row, "/pause") for row in (web, db, stale)])
    invoke("kill", "vendor", code=1)
    invoke("exec", "-d", "--dry-run", "web", "true")
    invoke("restart", "web", actions=[(web, "/restart")])
    invoke("stop", "-t", "0", "web", actions=[(web, "/stop?t=0")])
    invoke("stop", "web", actions=[(web, "/stop")])
    web["state"] = "exited"
    invoke("down", "web", actions=[(web, "")])
    invoke("down", "missing", "web", actions=[(web, "")])
    invoke("down", "missing", "--remove-orphans", "--rmi=all", "-v")
    invoke("rm", "-f", "web", actions=[(web, "stopped"), (web, "")])
    env["COMPOSE_PROJECT_NAME"] = "demo"
    assert invoke("ps", "db", "-q", named=False) == (db["id"] + "\n").encode()
    del env["COMPOSE_PROJECT_NAME"]
    (home / ".env").write_text("COMPOSE_PROJECT_NAME=demo\n")
    assert invoke("ps", "db", "-q", named=False) == (db["id"] + "\n").encode()
    (home / ".env").unlink()
    for args in (["ps"], ["-p", "demo", "-f", "missing.yaml", "ps"],
                 ["-p", "Demo", "ps"], ["-p", "demo", "up", "-d"],
                 ["-p", "demo", "-f", "missing.yml", "down", "--volumes"]):
        result = subprocess.run([binary, "compose", *args], cwd=home, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode and not select.select([listener], [], [], 0)[0], (args, result)

    (home / "compose.yaml").symlink_to("missing.yaml")
    result = subprocess.run([binary, "compose", "-p", "demo", "stop"], cwd=home, env=env,
                            capture_output=True, timeout=5)
    assert result.returncode and not select.select([listener], [], [], 0)[0], result

    child = home / "child"
    child.mkdir()
    (child / "base.yaml").write_text('services: {web: {image: "${IMAGE}:${TAG}"}}')
    (child / "extra.yaml").write_text("services: {db: {image: redis}}")
    (child / ".env").write_text("IMAGE=wrong\nTAG=stable\n")
    (home / ".env").write_text("IMAGE=alpine\nCOMPOSE_PATH_SEPARATOR=;\n"
                               "COMPOSE_FILE=child/base.yaml;child/extra.yaml\n")

    def images(*flags, cwd=home):
        return set(subprocess.check_output([binary, "compose", *flags, "config", "--images"],
                                           cwd=cwd, env=env, timeout=5).splitlines())

    assert images() == {b"alpine:stable", b"redis"}
    env.update(COMPOSE_FILE="child/extra.yaml:child/base.yaml", COMPOSE_PATH_SEPARATOR=":", IMAGE="busybox")
    assert images() == {b"busybox:stable", b"redis"}
    env["COMPOSE_FILE"] = "missing.yaml"
    assert images("-f", "child/extra.yaml") == {b"redis"}

    for key in ("COMPOSE_FILE", "COMPOSE_PATH_SEPARATOR", "IMAGE"):
        del env[key]
    nested = child / "nested" / "leaf"
    nested.mkdir(parents=True)
    (nested / ".env").write_text("IMAGE=local\n")
    (nested / "compose.override.yaml").write_text("services: {wrong: {image: ignored}}")
    (child / "docker-compose.yml").write_bytes((child / "base.yaml").read_bytes())
    (child / "compose.override.yaml").write_bytes((child / "extra.yaml").read_bytes())
    assert images(cwd=nested) == {b"local:stable", b"redis"}
    assert images("-f", "../../extra.yaml", cwd=nested) == {b"redis"}
    (child / "docker-compose.yml").write_text('services: {web: {image: "${IMAGE}:${TAG:-fallback}"}}')
    assert images("--project-directory", str(nested)) == {b"local:fallback", b"redis"}
    assert images("--workdir", str(nested)) == {b"local:fallback", b"redis"}
    (nested / "compose.yaml").write_text("services: {near: {image: nearest}}")
    assert images(cwd=nested) == {b"nearest", b"ignored"}


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        home = Path(directory)
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), home, listener)
    print("Compose pause, unpause, kill, rm and concurrent wait passed")
