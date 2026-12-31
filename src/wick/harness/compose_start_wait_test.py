"""Exercise Compose start --wait through an isolated engine socket."""
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time


def container(service, number, digit, state, project="trial"):
    return dict(id=digit * 64, name=f"{project}-{service}-{number}", state=state,
                resumable=True, owner=dict(project=project, service=service,
                                           number=number, hash="f" * 64),
                digest="e" * 64, private=False, published=False, bound=False)


def exercise(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"],
               DOCKER_HOST=f"unix://{home}/sock")
    (home / "compose.yaml").write_text("""services:
  api:
    image: alpine
    command: sleep 300
    scale: 2
  other:
    image: alpine
    command: sleep 300
  missing:
    image: alpine
""")
    snapshot = dict(capacity=8, images=[], volumes=False, publish=False,
                    export_path=None, writable=False, containers=[
                        container("api", 1, "a", "exited"),
                        container("api", 2, "b", "running"),
                        container("other", 1, "c", "running"),
                        container("api", 1, "d", "running", "foreign"),
                    ])

    def request(method, route, status, body=b"", waiting=False, delay=0):
        assert select.select([listener], [], [], 5)[0], (method, route)
        conn, _ = listener.accept()
        conn.settimeout(5)
        with conn, conn.makefile("rb") as stream:
            line = stream.readline().split()
            assert line[:2] == [method.encode(), route.encode()], line
            headers = {}
            for line in stream:
                if line == b"\r\n":
                    break
                key, value = line.split(b":", 1)
                headers[key.lower()] = value.strip()
            payload = stream.read(int(headers.get(b"content-length", b"0")))
            if waiting:
                # The caller must remain in the readiness request until it is answered.
                assert child.poll() is None
                assert not select.select([listener], [], [], 0.1)[0]
                assert child.poll() is None
            if status is None:
                # A readiness timeout closes the request without an engine reply.
                assert conn.recv(1) == b""
                return
            time.sleep(delay)
            conn.sendall(b"HTTP/1.1 " + status + b"\r\nConnection: close\r\n\r\n" + body)

        return payload

    def route(digit, action):
        return "/v1.52/containers/" + digit * 64 + "/" + action

    # The file has no ports. Use the staged Engine mappings, even after
    # the user edits the project. Cover created and retained containers.
    for supported in (False, True):
        staged = [container("api", 1, "a", "created"), container("api", 2, "b", "exited")]
        for row in staged:
            row.update(published=True, bindings=[
                dict(host=0, guest=80, address="loopback", protocol="tcp",
                     range=dict(first=32400, last=32499))])
        state = dict(snapshot, publish=True, multiple_ports=True, containers=staged,
                     start_port_hints=supported)
        with subprocess.Popen([binary, "compose", "-p", "trial", "start", "api"],
                              cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                request("GET", "/v1.52/wick/compose/v1", b"200 OK", json.dumps(state).encode())
                choices = set()
                for digit in "ab":
                    payload = request("POST", route(digit, "start"), b"204 No Content")
                    if supported:
                        ports = json.loads(payload)["WickPortHints"]
                        assert 32400 <= ports[0] <= 32499 and ports[1:] == [0]*7, ports
                        choices.add(ports[0])
                    else:
                        assert not payload, payload
                assert len(choices) == (2 if supported else 0)
                out, err = child.communicate(timeout=5)
                assert not child.returncode, (out, err)
            finally:
                if child.poll() is None:
                    child.kill()

    cases = [
        (("start", "api"), [("a", "start", b"204 No Content")], True),
        (("start", "--wait-timeout=1", "api"), [("a", "start", b"204 No Content")], True),
        (("start", "--wait-timeout=1", "--wait=false", "api"), [
            ("a", "start", b"204 No Content"),
        ], True),
        (("start", "--wait=false", "api"), [("a", "start", b"204 No Content")], True),
        (("start", "api", "--wait"), [
            ("a", "start", b"204 No Content"),
            ("a", "wick-ready", b"204 No Content"),
            ("b", "wick-ready", b"204 No Content"),
        ], True),
        (("start", "--wait", "--wait-timeout=0", "api"), [
            ("a", "start", b"204 No Content"),
            ("a", "wick-ready", b"204 No Content"),
            ("b", "wick-ready", b"204 No Content"),
        ], True),
        (("start", "--wait", "--wait-timeout=-1", "api"), [
            ("a", "start", b"204 No Content"),
            ("a", "wick-ready", b"204 No Content"),
            ("b", "wick-ready", b"204 No Content"),
        ], True),
        (("start", "--wait"), [
            ("a", "start", b"204 No Content"),
            ("a", "wick-ready", b"204 No Content"),
            ("b", "wick-ready", b"204 No Content"),
            ("c", "wick-ready", b"204 No Content"),
        ], True),
        (("start", "--wait", "api"), [
            ("a", "start", b"204 No Content"),
            ("a", "wick-ready", b"204 No Content"),
            ("b", "wick-ready", b"409 Conflict"),
        ], False),
        (("start", "--wait", "missing"), [], True),
        (("start", "--dry-run", "--wait", "--wait-timeout=1", "api"), [], True),
    ]
    for args, requests, success in cases:
        with subprocess.Popen([binary, "compose", "-p", "trial", *args],
                              cwd=home, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            try:
                request("GET", "/v1.52/wick/compose/v1", b"200 OK",
                        json.dumps(snapshot).encode())
                for digit, action, status in requests:
                    request("POST", route(digit, action), status,
                            waiting=action == "wick-ready")
                stdout, stderr = child.communicate(timeout=5)
                assert (child.returncode == 0) == success, (args, stdout, stderr)
                if not success:
                    assert b"not healthy" in (stdout + stderr).lower(), (stdout, stderr)
                assert not select.select([listener], [], [], 0)[0], args
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()

    # One deadline spans a resumed replica and an already-running replica.
    # A stalled second request must close without any rollback or other mutations.
    with subprocess.Popen([binary, "compose", "-p", "trial", "start", "--wait",
                           "--wait-timeout=2", "api"], cwd=home, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            request("GET", "/v1.52/wick/compose/v1", b"200 OK",
                    json.dumps(snapshot).encode())
            # Starting the container is outside the final readiness budget.
            request("POST", route("a", "start"), b"204 No Content", delay=2.1)
            start = time.monotonic()
            request("POST", route("a", "wick-ready"), b"204 No Content", delay=1.4)
            request("POST", route("b", "wick-ready"), None)
            elapsed = time.monotonic() - start
            stdout, stderr = child.communicate(timeout=5)
            assert child.returncode != 0, (stdout, stderr)
            assert b"readiness timeout" in (stdout + stderr).lower(), (stdout, stderr)
            assert 1.8 <= elapsed < 3, elapsed
            assert not select.select([listener], [], [], 0)[0]
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()

    # Repeating start --wait on running containers still performs readiness checks.
    snapshot["containers"][0]["state"] = "running"
    with subprocess.Popen([binary, "compose", "-p", "trial", "start", "--wait", "--wait-timeout=10", "api"],
                          cwd=home, env=env, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as child:
        try:
            request("GET", "/v1.52/wick/compose/v1", b"200 OK",
                    json.dumps(snapshot).encode())
            for digit in ("a", "b"):
                request("POST", route(digit, "wick-ready"), b"204 No Content", waiting=True)
            stdout, stderr = child.communicate(timeout=5)
            assert child.returncode == 0, (stdout, stderr)
            assert not select.select([listener], [], [], 0)[0]
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()


    # A targeted start includes transitive dependencies and gates running
    # providers too. Each wait gets its own window before final readiness.
    project = home / "compose.yaml"
    project.write_text("""services:
  job: {image: alpine}
  db:
    image: alpine
    depends_on: {job: {condition: service_completed_successfully, x-stage: init}}
  api:
    image: alpine
    depends_on: {db: {condition: service_healthy, x-note: {scope: readiness}}}
""")
    snapshot["containers"] = [container("job", 1, "a", "exited"),
                              container("db", 1, "b", "running"),
                              container("api", 1, "c", "exited")]

    def gated(args, actions, success, *, skipped=False, restart=False):
        nonlocal child
        command = ["restart", "-t", "0", *args] if restart else ["start", *args, "api"]
        with subprocess.Popen([binary, "compose", "-p", "trial", *command],
                              cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                request("GET", "/v1.52/wick/compose/v1", b"200 OK", json.dumps(snapshot).encode())
                for digit, action, delay in actions:
                    status = b"204 No Content"
                    body = b""
                    if action in ("wait", "failed-job", "malformed"):
                        status = b"200 OK"
                        body = {"wait": b'{"StatusCode":0}', "failed-job": b'{"StatusCode":17}',
                                "malformed": b"{}"}[action]
                        action = "wait?condition=not-running"
                    elif action == "unhealthy":
                        action, status = "wick-health", b"409 Conflict"
                    request("POST", route(digit, action), None if delay is None else status,
                            body, delay=delay or 0)
                out, err = child.communicate(timeout=4)
                assert (child.returncode == 0) == success, (args, out, err)
                if skipped:
                    assert b"optional dependency" in err, (out, err)
                    if success:
                        assert b"not ready" not in err, (out, err)
                    else:
                        assert b"readiness timeout" in err, (out, err)
                assert not select.select([listener], [], [], 0)[0]
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()

    start = [("a", "start", 0)]
    gate = start + [("a", "wait", .6), ("b", "wick-health", .6)]
    gated(["--wait-timeout=1", "--wait"], gate + [("c", "start", 0),
          ("b", "wick-ready", .6), ("c", "wick-ready", 0)], True)
    gated(["--wait-timeout=1"], start + [("a", "wait", None)], False)
    gated(["--wait-timeout=1"], start + [("a", "wait", 0), ("b", "wick-health", None)], False)
    required = project.read_text()
    project.write_text(required.replace("condition: service_healthy",
                                        "condition: service_healthy, required: false"))
    gated(["--wait-timeout=1"], start + [("a", "wait", 0), ("b", "wick-health", None),
                                         ("c", "start", 0)], True, skipped=True)
    gated([], start + [("a", "wait", 0), ("b", "unhealthy", 0),
                       ("c", "start", 0)], True, skipped=True)
    project.write_text(required.replace("condition: service_completed_successfully",
                                        "condition: service_completed_successfully, required: false"))
    gated([], start + [("a", "failed-job", 0), ("b", "wick-health", 0),
                       ("c", "start", 0)], True, skipped=True)
    gated(["--wait-timeout=1"], start + [("a", "malformed", 0)], False)
    optional_job = start + [("a", "wait", None), ("b", "wick-health", 0), ("c", "start", 0)]
    gated(["--wait-timeout=1"], optional_job, True, skipped=True)
    # Final readiness has a separate, mandatory deadline. A running job
    # must still exit successfully, even if its consumer skipped the gate.
    gated(["--wait", "--wait-timeout=1"], optional_job + [("a", "wait", 0),
          ("b", "wick-ready", 0), ("c", "wick-ready", 0)], True, skipped=True)
    gated(["--wait", "--wait-timeout=1"], optional_job + [("a", "wait", None)], False, skipped=True)
    project.write_text(required)
    # Compose 5.8.1 restart.go waits only on restart-propagating edges.
    project.write_text(required.replace("condition:", "restart: true, condition:"))
    snapshot["containers"][2]["state"] = "running"
    reboot = start + [("a", "wait", 0), ("b", "restart?t=0", 0)]
    gated(["job"], reboot + [("b", "wick-health", 0), ("c", "restart?t=0", 0)], True, restart=True)
    gated(["job"], reboot + [("b", "unhealthy", 0)], False, restart=True)
    gated(["job"], start + [("a", "failed-job", 0)], False, restart=True)
    gated(["--no-deps", "db"], [("b", "restart?t=0", 0)], True, restart=True)
    project.write_text(required)
    gated(["db", "api"], [("b", "restart?t=0", 0), ("c", "restart?t=0", 0)], True, restart=True)
    snapshot["containers"][2]["state"] = "exited"
    snapshot["containers"].pop(1)
    gated([], start + [("a", "wait", 0)], False)
    project.write_text(project.read_text().replace("condition: service_healthy",
                                                   "condition: service_healthy, required: false"))
    gated([], start + [("a", "wait", 0), ("c", "start", 0)], True)
    snapshot["containers"] = [container("api", 1, "d", "running", "foreign")]
    project.write_text("services: {api: {image: alpine}}")
    gated([], [], False)
    project.write_text("services: {api: {image: alpine, scale: 0}}")
    gated([], [], True)


def exercise_live(binary, home):
    """Run the same readiness workflow against a fresh signed runtime."""
    env = dict(HOME=str(home), PATH=os.environ["PATH"])
    (home / "compose.yaml").write_text("""services:
  api:
    image: alpine
    command: ["sh", "-c", "if [ ! -f /tmp/hold-ready ]; then sleep 2; touch /tmp/ready; fi; exec sleep 300"]
    stop_grace_period: 1s
    healthcheck:
      test: ["CMD", "test", "-f", "/tmp/ready"]
      interval: 1s
      timeout: 1s
      retries: 10
  unhealthy:
    image: alpine
    command: sleep 300
    stop_grace_period: 1s
    healthcheck:
      test: ["CMD", "false"]
      interval: 1s
      timeout: 1s
      retries: 2
""")

    def run(*args, check=True):
        return subprocess.run([binary, *args], cwd=home, env=env, check=check,
                              capture_output=True, text=True, timeout=120)

    def stack(*args, **kwargs):
        return run("compose", "-p", "trial", *args, **kwargs)

    try:
        stack("up", "-d")
        ids = {service: stack("ps", "-q", service).stdout.strip()
               for service in ("api", "unhealthy")}
        assert all(ids.values())
        stack("start", "--wait", "api")
        assert run("inspect", "-f", "{{.State.Health.Status}}",
                   ids["api"]).stdout.strip() == "healthy"
        stack("exec", "-T", "api", "touch", "/tmp/hold-ready")
        stack("exec", "-T", "api", "rm", "-f", "/tmp/ready")
        stack("stop", "api")
        failed = stack("start", "--wait", "--wait-timeout=1", "api", check=False)
        assert failed.returncode != 0, failed
        assert "readiness timeout" in (failed.stdout + failed.stderr).lower(), failed
        assert stack("ps", "-q", "api").stdout.strip() == ids["api"]
        assert run("inspect", "-f", "{{.State.Running}}",
                   ids["api"]).stdout.strip() == "true"
        stack("exec", "-T", "api", "touch", "/tmp/ready")
        stack("start", "--wait", "--wait-timeout=10", "api")
        assert run("inspect", "-f", "{{.State.Health.Status}}",
                   ids["api"]).stdout.strip() == "healthy"
        stack("start", "--wait", "api")
        failed = stack("start", "--wait", "unhealthy", check=False)
        assert failed.returncode != 0, failed
        for service, original in ids.items():
            assert stack("ps", "-q", service).stdout.strip() == original
            assert run("inspect", "-f", "{{.State.Running}}",
                       original).stdout.strip() == "true"
        stack("down")
        assert not stack("ps", "-a", "-q").stdout.strip()
        # Start an existing job, health-gated database and dependent by
        # selecting only the final service. No step may recreate a container.
        (home / "compose.yaml").write_text("""services:
  migrate:
    image: alpine
    command: ["sh", "-c", "sleep 2; exit 0"]
  db:
    image: alpine
    command: sleep 300
    stop_grace_period: 0s
    depends_on: {migrate: {condition: service_completed_successfully}}
    healthcheck:
      test: ["CMD", "true"]
      interval: 200ms
  web:
    image: alpine
    command: sleep 300
    stop_grace_period: 0s
    depends_on: {db: {condition: service_healthy}}
""")
        stack("create")
        original = stack("ps", "-aq").stdout.splitlines()
        assert len(original) == 3, original
        failed = stack("start", "--wait-timeout=1", "web", check=False)
        assert failed.returncode != 0 and "readiness timeout" in (failed.stdout + failed.stderr).lower(), failed
        assert not stack("ps", "-q", "web").stdout.strip()
        assert not stack("ps", "-q", "db").stdout.strip()
        stack("start", "--wait-timeout=10", "--wait", "web")
        assert stack("ps", "-aq").stdout.splitlines() == original
        assert stack("ps", "-q", "web").stdout.strip()
        assert stack("ps", "-q", "db").stdout.strip()
        stack("down")
        failed = stack("up", "-d", "--wait-timeout=1", "web", check=False)
        assert failed.returncode != 0 and "readiness timeout" in (failed.stdout + failed.stderr).lower(), failed
        assert not stack("ps", "-q", "web").stdout.strip()
        stack("down")
        project = home / "compose.yaml"
        required = project.read_text()
        project.write_text(required.replace("condition: service_completed_successfully",
                                            "condition: service_completed_successfully, required: false"))
        skipped = stack("up", "-d", "--wait-timeout=1", "web")
        assert "optional dependency migrate" in skipped.stderr, skipped
        assert stack("ps", "-q", "web").stdout.strip()
        stack("down")
        project.write_text(required)
        stack("up", "-d", "--scale", "db=0", "web")
        assert stack("ps", "-q", "web").stdout.strip()
        assert not stack("ps", "-q", "db").stdout.strip()
        stack("down")
    finally:
        run("engine", "stop")


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        home = Path(directory)
        if sys.argv[2:] == ["--live"]:
            exercise_live(binary, home)
        else:
            assert not sys.argv[2:]
            with socket.socket(socket.AF_UNIX) as listener:
                listener.bind(str(home / "sock"))
                listener.listen()
                exercise(binary, home, listener)
    print("Compose start readiness and reuse passed")
