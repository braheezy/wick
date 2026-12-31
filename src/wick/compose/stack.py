"""Run native Compose against isolated Wick pools. Never use the ambient engine."""
from pathlib import Path
import hashlib
import http.client
import json
import os
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time


def attached_runs(env, invoke, streaming):
    # Each child stays alive until all four have delivered output. Releasing
    # them in reverse order checks stream ownership across independent exits.
    children = {}
    try:
        for i in range(4):
            name = f"job{i}"
            command = (f"printf '{name}\\000ready\\n'; "
                       "for i in $(seq 1 400); do [ ! -e /tmp/go ] || break; sleep 0.05; done; "
                       f"printf '{name}-err' >&2; printf '{name}-out'; exit {i}")
            children[name] = subprocess.Popen(
                ["docker", "run", "--rm", "--name", name, "--network", "none",
                 "alpine", "sh", "-ec", command], env=env,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        for name, child in children.items():
            assert select.select([child.stdout], [], [], 10)[0], name
            ready = child.stdout.readline()
            if ready != name.encode() + b"\x00ready\n":
                raise RuntimeError((name, ready, child.communicate(timeout=2)))
        assert len(invoke("docker", "ps", "-q").splitlines()) == 4
        invoke("docker", "run", "--rm", "alpine", "true", fail=True)
        for name, child in reversed(children.items()):
            invoke("docker", "exec", name, "touch", "/tmp/go")
            out, err = child.communicate(timeout=10)
            assert (child.returncode, out, err) == (int(name[-1]), f"{name}-out".encode(),
                                                   f"{name}-err".encode()), (name, out, err)
    finally:
        for child in children.values():
            child.kill()
            child.wait(timeout=5)
    assert not invoke("docker", "ps", "-aq")
    for size, code in ((4096, 0), (4097, 0 if streaming else 125)):
        result = subprocess.run(["docker", "run", "--rm", "alpine", "head", "-c",
                                 str(size), "/dev/zero"], env=env, capture_output=True, timeout=15)
        assert result.stdout == bytes(size if streaming else 4096) and result.returncode == code, (size, result.returncode)
    assert not invoke("docker", "ps", "-aq")
    print("Verified four overlapping attached runs, stream isolation, exit codes and output bounds")


def commands(wick, config, env, compose, invoke, inspect):
    import signal

    def command(*args, status=0):
        result = subprocess.run([wick, "compose", *args], cwd=config.parent, env=env,
                                text=True, capture_output=True, timeout=15)
        assert result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout, result.stderr

    def interrupt(args, expected):
        child = subprocess.Popen([wick, "compose", *args], cwd=config.parent, env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert select.select([child.stdout], [], [], 10)[0], args
            line = child.stdout.readline()
            if not line:
                raise AssertionError((args, child.communicate(timeout=5)))
            assert line == b"ready\n", (args, line)
            child.send_signal(signal.SIGINT)
            output = child.communicate(timeout=10)
            assert child.returncode == expected, (args, child.returncode, output)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()

    services = dict(db=dict(image="alpine", command="sleep 300"),
                    app=dict(image="alpine", command=["sh", "-c", "echo old; echo ready; sleep 300"],
                             environment={"VALUE": "initial"}, depends_on=["db"]))
    config.write_text(json.dumps(dict(name="trial", services=services)))
    compose("up", "-d")
    original = {name: inspect(name)["Id"] for name in services}
    assert compose("ps", "-q", "app").strip() == original["app"]
    assert set(compose("ps", "--services").splitlines()) == set(services)
    assert json.loads(compose("ps", "--format", "json", "db"))["ID"] == original["db"][:12]
    assert json.loads(compose("ps", "--no-trunc", "--format", "json", "db"))["ID"] == original["db"]
    args = ["-T", "-w", "/tmp", "-e", "VALUE=changed", "app", "sh", "-c",
            'echo "$VALUE:$PWD"; echo problem >&2; exit 17']
    assert command("exec", "--index", "1", *args, status=17) == ("changed:/tmp\n", "problem\n")
    compose("exec", "--index", "2", "app", "true", fail=True)
    assert compose("logs", "--tail=1", "app") == "app-1 | ready\n"
    interrupt(["logs", "-f", "--tail", "1", "--no-log-prefix", "app"], -signal.SIGINT)
    assert command("run", "--rm", *args, status=17) == ("changed:/tmp\n", "problem\n")
    interrupt(["run", "--rm", "--no-deps", "app", "sh", "-c", "echo ready; sleep 300"], 130)
    assert len(invoke("docker", "ps", "-aq").splitlines()) == 2
    assert all(inspect(name)["Id"] == original[name] for name in services)
    compose("exec", "app", "touch", "/tmp/saved")
    compose("stop", "-t", "0", "app")
    assert not compose("ps", "-q", "app")
    assert compose("ps", "--status", "exited", "-q").strip() == original["app"]
    assert len(compose("ps", "-aq").splitlines()) == 2
    for args in (("start", "app"), ("restart", "app"), ("up", "-d", "app")):
        assert "start app" in compose(*args)
        assert inspect("app")["Id"] == original["app"]
        compose("exec", "app", "test", "-f", "/tmp/saved")
        assert not compose("start", "app")
        compose("stop", "-t", "0", "app")
    compose("down", "-t", "0")
    assert command("run", "--rm", "app", "echo", "done") == ("done\n", "")
    assert compose("ps", "--services") == "db\n"
    compose("down", "-t", "0")
    # Follow both replicas before releasing the second one. An idle first
    # socket must never hold up the second replica's new output.
    script = "echo waiting; while [ ! -f /tmp/go ]; do sleep 0.05; done; echo live; sleep 300"
    config.write_text(json.dumps(dict(name="trial", services=dict(
        worker=dict(image="alpine", scale=2, command=["sh", "-ec", script])))))
    compose("up", "-d")
    follower = subprocess.Popen([wick, "compose", "logs", "-f", "worker"], cwd=config.parent,
                                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
    try:
        def line():
            assert select.select([follower.stdout], [], [], 5)[0]
            return follower.stdout.readline()
        assert {line(), line()} == {b"worker-1 | waiting\n", b"worker-2 | waiting\n"}
        compose("exec", "--index=2", "worker", "touch", "/tmp/go")
        assert line() == b"worker-2 | live\n"
        assert compose("logs", "--index", "1", "--no-log-prefix", "worker") == "waiting\n"
    finally:
        follower.terminate()
        follower.wait(timeout=5)
    compose("down", "-t", "0")
    print("Verified Compose ps, logs, exec, run, interruption and one-off cleanup")


def profiles(config, compose, inspect):
    # Only three slots. The peer shares the target's profile but must never
    # consume one, open a file, build an image or contact a registry.
    base = dict(image="alpine", command="sleep 300")
    services = {
        "tool": dict(base, profiles=["dev"], depends_on=["worker"],
                     build={"context": ".", "additional_contexts": ["src=service:source"]}),
        "source": dict(build=".", profiles=["dev"], env_file="missing.env"),
        "worker": dict(base, profiles=["dev"], depends_on=["db"]),
        "db": base,
        "peer": dict(image="missing.invalid/peer", profiles=["dev"], env_file="missing.env"),
        "builder": dict(build="./missing-build", profiles=["dev"]),
        "private": dict(base, profiles=["dev"], secrets=["token"]),
    }
    config.write_text(json.dumps(dict(name="trial", services=services,
                                      secrets={"token": {"file": "missing.secret"}})))
    compose("up", "-d")
    db = inspect("db")["Id"]
    compose("up", "-d", "--no-deps", "tool")
    tool = inspect("tool")["Id"]
    assert "trial-worker-1" not in compose("--profile", "*", "ps")
    compose("up", "-d", "tool", "tool")
    worker = inspect("worker")["Id"]
    assert inspect("tool")["Id"] == tool and inspect("db")["Id"] == db
    compose("up", "-d", "--force-recreate", "-t", "0", "tool")
    assert inspect("tool")["Id"] != tool
    assert inspect("worker")["Id"] == worker and inspect("db")["Id"] == db
    compose("down", "-t", "0", "tool")
    assert inspect("worker")["Id"] == worker and inspect("db")["Id"] == db
    compose("up", "-d", "tool", "unknown", fail=True)
    compose("down", "-t", "0")
    assert inspect("worker")["Id"] == worker
    assert "trial-tool-1" not in compose("--profile", "*", "ps")
    compose("--profile", "*", "down", "-t", "0")
    assert "trial-" not in compose("--profile", "*", "ps")
    print("Verified targeted startup, transitive dependencies, profile isolation and teardown")


def policies(config, compose, invoke, inspect):
    def wait(name, predicate):
        for _ in range(120):
            row = inspect(name)
            if predicate(row):
                return row
            time.sleep(0.04)
        raise AssertionError(row)

    def service(policy, script):
        return dict(image="alpine", restart=policy, command=["sh", "-ec", script])

    def save(**services):
        config.write_text(json.dumps(dict(name="trial", services=services)))

    save(fail=service("on-failure:3", "echo attempt; exit 17"),
         ok=service("on-failure", "exit 0"), once=service("no", "exit 7"))
    start = time.monotonic()
    compose("up", "-d")
    failed = wait("fail", lambda r: r["State"]["Status"] == "exited")
    assert failed["RestartCount"] == 3 and failed["State"]["ExitCode"] == 17, failed
    assert time.monotonic() - start >= 0.68
    assert failed["HostConfig"]["RestartPolicy"] == dict(Name="on-failure", MaximumRetryCount=3)
    assert invoke("docker", "logs", "trial-fail-1").count("attempt") == 4
    for name in ("ok", "once"):
        assert wait(name, lambda r: r["State"]["Status"] == "exited")["RestartCount"] == 0
    compose("down", "-t", "0")

    recovering = service("unless-stopped",
                         "if ! test -f /tmp/first; then touch /tmp/first; exit 0; fi; exec sleep 300")
    recovering.update(tty=True, stdin_open=True)
    recovering["command"][2] = "test -t 0 && test -t 1 && test -t 2 || exit 42; " + recovering["command"][2]
    recovering["healthcheck"] = dict(test=["CMD", "test", "-f", "/tmp/first"],
                                      interval="1s", timeout="1s", retries=1)
    save(api=recovering, loop=service("always", "exit 0"), peer=service("no", "sleep 300"))
    compose("up", "-d")
    row = wait("api", lambda r: r["State"]["Health"]["Status"] == "healthy")
    assert row["RestartCount"] == 1, row
    assert sorted(compose("plan").splitlines()) == ["keep api", "keep loop", "keep peer"]
    compose("exec", "peer", "nslookup", "api", "10.74.0.1")
    compose("exec", "api", "rm", "/tmp/first")
    unhealthy = wait("api", lambda r: r["State"]["Health"]["Status"] == "unhealthy")
    assert unhealthy["RestartCount"] == 1
    compose("exec", "api", "touch", "/tmp/first")
    compose("restart", "-t", "0", "api")
    assert inspect("api")["RestartCount"] == 1
    wait("loop", lambda r: r["State"]["Restarting"] and r["RestartCount"] >= 5)
    assert "trial-loop-1" in compose("ps", "--status", "restarting")
    compose("exec", "loop", "true", fail=True)
    compose("stop", "-t", "0", "loop")
    compose("stop", "-t", "0", "api")
    time.sleep(0.25)
    for name in ("api", "loop"):
        assert inspect(name)["State"]["Status"] == "exited"
    compose("start", "loop", "api")
    wait("loop", lambda r: r["State"]["Restarting"])
    wait("api", lambda r: r["State"]["Health"]["Status"] == "healthy")
    compose("down", "-t", "0")
    api = service("any", "exec sleep 300")
    api["healthcheck"] = dict(test=["CMD", "true"], interval="100ms", timeout="1s")
    save(api=api, once=service("none", "exit 7"), limited=service("on-failure:+1", "exit 3"))
    compose("up", "-d")
    assert inspect("api")["HostConfig"]["RestartPolicy"]["Name"] == "always"
    assert wait("once", lambda r: r["State"]["Status"] == "exited")["RestartCount"] == 0
    assert wait("limited", lambda r: r["State"]["Status"] == "exited")["RestartCount"] == 1
    compose("down", "-t", "0")
    one_off = compose("run", "-d", "api").strip()
    try:
        for _ in range(120):
            row = json.loads(invoke("docker", "inspect", one_off))[0]
            if row["State"].get("Health", {}).get("Status") == "healthy":
                break
            time.sleep(0.04)
        else:
            raise AssertionError(row)
        assert row["HostConfig"]["RestartPolicy"]["Name"] == "no", row
    finally:
        invoke("docker", "rm", "-f", one_off)
    print("Verified retry budgets, aliases, backoff, retained roots, one-off health and stop during restart")


def fetch_application(invoke, port):
    for _ in range(50):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
        try:
            conn.request("GET", "/banner")
            response = conn.getresponse()
            if response.status == 200 and response.read(32) == b"ready":
                return
        except (OSError, http.client.HTTPException):
            pass
        finally:
            conn.close()
        time.sleep(0.05)
    raise AssertionError(invoke("docker", "logs", "trial-web-1"))


def application(root, config, compose, invoke, inspect, cold=False):
    # The regular mount suite uses preloaded Alpine. The application
    # suite builds a distinct tag once and boots a second pool without BuildKit.
    dockerfile = root / "src/Dockerfile"
    dockerfile.write_text(
        "FROM alpine@sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a\n"
        "COPY revision /revision\n"
        "RUN --mount=type=secret,id=build_key,required=true "
        "test -s /run/secrets/build_key && test -s /revision\n"
        "RUN test ! -e /run/secrets/build_key\n")
    build_key = root / "build.key"
    build_key.write_text("temporary-build-input")
    revision = root / "src/revision"
    revision.write_text("one")
    (root / "src/banner").write_text("ready")
    (root / "app.env").write_text("COLOR=blue\nREGION=west\n")
    (root / "app.labels").write_text("team=tools\n")
    token = root / "app.key"
    token.write_text("fixture-only")
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    config.write_text(r"""name: trial
x-app: &app
  image: alpine
  user: "12345:23456"
  pid: private
  stop_grace_period: 1s
  restart: unless-stopped
services:
  db:
    <<: *app
    user: "65534:65534"
    volumes: ["state:/data"]
    command: sleep 300
    healthcheck:
      test: ["CMD", "test", "-r", "/proc/1/status"]
      interval: 1s
      timeout: 1s
      retries: 3
  web:
    <<: *app
    profiles: [app]
    image: WEB_IMAGE
    build: {context: ./src, secrets: [build_key]}
    env_file: app.env
    environment: {COLOR: green}
    label_file: app.labels
    secrets: [key]
    extra_hosts: ["fixture.local=192.0.2.10"]
    volumes: ["./src:/src:ro"]
    ports: ["127.0.0.1:PORT:8080"]
    depends_on: {db: {condition: service_healthy}}
    entrypoint: ["sh", "-ec"]
    command:
      - |
        test "$$(wc -c < /run/secrets/key)" -eq 12
        test "$$COLOR:$$REGION" = green:west
        grep -q fixture.local /etc/hosts
        while :; do
          { printf 'HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\n'; cat /src/banner; } | nc -l -p 8080 >/dev/null
        done
  optional:
    <<: *app
    profiles: [optional]
    pid: host
    command: sleep 300
networks:
  default: {name: trial-local}
secrets:
  key: {file: app.key}
  build_key: {file: build.key}
volumes:
  state: {}
""".replace("PORT", str(port)).replace("WEB_IMAGE", "trial-web:dev" if cold else "alpine"))

    def app(*args, **kwargs):
        return compose("--profile", "app", *args, **kwargs)

    def ids():
        return [inspect(name)["Id"] for name in ("db", "web")]

    assert {k.split("-", 2)[2] for k in json.loads(app("build", "--print"))["target"]} == {"web"}
    plan = app("plan")
    assert "optional" not in plan
    if cold:
        assert "build web" in plan
        app("up", "-d", "--no-build", fail=True)
        assert not invoke("docker", "ps", "-aq")
    started = app("up", "-d")
    if cold:
        assert "build web" in started
        assert "temporary-build-input" not in json.dumps(inspect("web"))
        assert app("exec", "web", "cat", "/revision") == "one"
    fetch_application(invoke, port)
    app("exec", "db", "sh", "-ec", "echo kept >/data/value")
    assert inspect("db")["State"]["Health"]["Status"] == "healthy"
    web = inspect("web")
    assert web["HostConfig"]["PidMode"] == "private"
    assert web["Config"]["Labels"]["team"] == "tools"
    assert "fixture-only" not in json.dumps(web)
    assert app("exec", "web", "cat", "/proc/1/comm").strip() == "sh"
    before = ids()
    assert app("up", "-d") == "keep db\nhealthy db\nkeep web\n"
    assert ids() == before
    if cold:
        revision.write_text("two")
        assert app("exec", "web", "cat", "/src/revision") == "two"
        assert app("exec", "web", "cat", "/revision") == "one"
        build_key.unlink()
        app("up", "-d", "--build", fail=True)
        assert ids() == before
        fetch_application(invoke, port)
        build_key.write_text("temporary-build-input")
        assert "build web" in app("up", "-d", "--build")
        rebuilt = ids()
        assert rebuilt[0] == before[0] and rebuilt[1] != before[1]
        before = rebuilt
        assert app("exec", "web", "cat", "/revision") == "two"
        original = dockerfile.read_text()
        dockerfile.write_text("INVALID instruction\n")
        app("up", "-d", "--build", fail=True)
        dockerfile.write_text(original)
        assert ids() == before
        fetch_application(invoke, port)
        build_key.unlink()
        print("Verified cold BuildKit solve, build secret, failed build and selective rebuild")
    compose("--profile", "*", "up", "-d", fail=True)
    (root / "app.labels").write_text("team=infra\n")
    token.unlink()
    app("up", "-d", fail=True)
    assert ids() == before
    fetch_application(invoke, port)
    token.write_text("fixture-only")
    app("up", "-d")
    after = ids()
    assert before[0] == after[0] and before[1] != after[1]
    assert inspect("web")["Config"]["Labels"]["team"] == "infra"
    fetch_application(invoke, port)
    assert app("exec", "db", "cat", "/data/value") == "kept\n"
    app("down")
    assert not invoke("docker", "ps", "-aq")
    if not cold:
        invoke("docker", "volume", "rm", "trial_state")
    print("Verified application profile, health, HTTP, secrets, failed preflight and selective recreation")
    return port


def reuse_application(compose, invoke):
    def app(*args):
        return compose("--profile", "app", *args)

    assert "trial_state" in invoke("docker", "volume", "ls", "-q").splitlines()
    model = json.loads(app("config", "--format", "json"))
    port = int(model["services"]["web"]["ports"][0]["published"])
    result = app("up", "-d")
    fetch_application(invoke, port)
    assert "build " not in result and "pull " not in result, result
    assert app("exec", "web", "cat", "/revision") == "two"
    assert app("exec", "db", "cat", "/data/value") == "kept\n"
    app("down")
    invoke("docker", "volume", "rm", "trial_state")
    assert not invoke("docker", "volume", "ls", "-q")
    print("Verified rebuilt image and named data after VM restart without BuildKit")
    return port


def docker_compose_services(config, invoke, inspect, resume):
    # Keep the real Docker Compose plugin on the disposable pool socket.
    plugin = shutil.which("docker-compose")
    if plugin and not resume:
        plugins = config.parent / "config/cli-plugins"
        plugins.mkdir(parents=True, exist_ok=True)
        (plugins / "docker-compose").symlink_to(Path(plugin).resolve())

    def stock(*args):
        return invoke("docker", "compose", *args).strip()

    print(stock("version"))
    if resume:
        return docker_compose_volumes(config, stock, invoke, True)
    invoke("docker", "pull", "alpine")
    service = dict(image="alpine", network_mode="none", command=["sleep", "120"])
    api = dict(service, command=["sh", "-c", "echo ready; exec sleep 120"],
               labels={"tier": "app=one"}, environment={"ANSWER": "42"})
    config.write_text(json.dumps(dict(name="trial", services=dict(api=api, db=service, job=service))))
    stock("up", "-d")
    ids = set(stock("ps", "-q").splitlines())
    assert len(ids) == 3
    assert "sleep 120" in stock("ps")
    assert "trial" in stock("ls")
    assert not stock("-p", "unrelated", "ps", "-q")
    assert inspect("api")["Config"]["Labels"]["tier"] == "app=one"
    assert invoke("docker", "ps", "-q", "--no-trunc", "--filter", "label=tier=app=one").strip() == inspect("api")["Id"]
    stock("up", "-d")
    assert set(stock("ps", "-q").splitlines()) == ids
    assert stock("exec", "-T", "--interactive=false", "api", "printenv", "ANSWER") == "42"
    assert "ready" in stock("logs", "api")
    api_id = inspect("api")["Id"]
    stock("exec", "-T", "--interactive=false", "api", "touch", "/tmp/preserved")
    stock("stop", "-t", "0", "api")
    stock("start", "api")
    assert inspect("api")["Id"] == api_id
    stock("exec", "-T", "--interactive=false", "api", "test", "-f", "/tmp/preserved")
    stock("restart", "-t", "0", "api")
    stock("stop", "-t", "0", "job")
    assert len(stock("ps", "-q").splitlines()) == 2
    assert set(stock("ps", "-aq").splitlines()) == ids
    stock("down", "-t", "0")
    assert not invoke("docker", "ps", "-aq")
    # Reuse slots across projects and verify filtered removal.
    stock("up", "-d", "api")
    first = inspect("api")["Id"]
    replacement_guards(invoke, inspect("api"))
    api["privileged"] = True
    config.write_text(json.dumps(dict(name="trial", services=dict(api=api, db=service, job=service))))
    invoke("docker", "compose", "up", "-d", "api", fail=True)
    assert inspect("api")["Id"] == first
    assert stock("exec", "-T", "--interactive=false", "api", "printenv", "ANSWER") == "42"
    del api["privileged"]
    api["environment"]["ANSWER"] = "43"
    config.write_text(json.dumps(dict(name="trial", services=dict(api=api, db=service, job=service))))
    stock("up", "-d", "-t", "0", "api")
    assert inspect("api")["Id"] != first
    assert stock("exec", "-T", "--interactive=false", "api", "printenv", "ANSWER") == "43"
    stock("-p", "other", "up", "-d", "db")
    stock("down", "-t", "0")
    assert stock("-p", "other", "exec", "-T", "--interactive=false", "db", "echo", "alive") == "alive"
    stock("-p", "other", "down", "-t", "0")
    assert not invoke("docker", "ps", "-aq")
    print("Verified Compose discovery, reuse, guarded replacement, exec, logs, restart and scoped removal")
    stopped_containers(invoke)
    docker_compose_bridge(config, stock, invoke, inspect)
    docker_compose_volumes(config, stock, invoke, False)


def replacement_guards(invoke, original):
    # Exercise the intermediate state that Compose normally removes immediately.
    labels = []
    for key, value in original["Config"]["Labels"].items():
        labels.extend(["--label", f"{key}={value}"])

    def stage(prefix, fail=False):
        return invoke("docker", "create", "--name", prefix + "_trial-api-1",
                      "--network", "none", *labels, "alpine", "true", fail=fail).strip()

    prefix = original["Id"][:12]
    stage(f"{int(prefix, 16) ^ 1:012x}", fail=True)
    pending = stage(prefix)
    invoke("docker", "start", pending, fail=True)
    invoke("docker", "rename", pending, "unrelated", fail=True)
    invoke("docker", "rename", pending, "trial-api-1", fail=True)
    assert json.loads(invoke("docker", "inspect", pending))[0]["State"]["Status"] == "created"
    invoke("docker", "rm", pending)


def stopped_containers(invoke):
    def docker(*args, **kwargs):
        return invoke("docker", *args, **kwargs).strip()

    def state():
        return json.loads(docker("inspect", "sleeper"))[0]

    cid = docker("run", "-d", "--name", "sleeper", "--network", "none",
                 "alpine", "sh", "-ec", "echo boot; exec sleep 120")
    for index in range(3):
        docker("exec", "sleeper", "sh", "-ec", f"echo {index} >/tmp/value")
        docker("stop", "-t", "0", "sleeper")
        assert state()["State"]["Status"] == "exited"
        if index == 1:
            docker("restart", "-t", "0", "sleeper")
        else:
            docker("start", "sleeper")
        assert state()["Id"] == cid and state()["State"]["Running"]
        assert docker("exec", "sleeper", "cat", "/tmp/value") == str(index)
    assert docker("logs", "sleeper").splitlines() == ["boot"] * 4
    docker("rm", "-f", "sleeper")
    # An immediate natural exit must still publish its writable tree.
    docker("run", "-d", "--name", "sleeper", "--network", "none", "alpine", "sh", "-ec",
           "test ! -e /tmp/value; if test -e /tmp/first; then exit 7; fi; touch /tmp/first")
    assert docker("wait", "sleeper") == "0"
    docker("start", "sleeper")
    assert docker("wait", "sleeper") == "7"
    docker("rm", "sleeper")
    print("Verified stopped container roots, repeated starts, logs, immediate exits and slot reuse")


def docker_compose_volumes(config, stock, invoke, resume):
    writer = dict(image="alpine", command=["sleep", "120"],
                  volumes=["data:/data", "cache:/cache", "shared:/external"])
    reader = dict(image="alpine", command=["sleep", "120"], volumes=["data:/view:ro"])
    volumes = dict(data=dict(labels={"tier": "db=local"}), cache=dict(name="local_cache"),
                   shared=dict(external=True))
    config.write_text(json.dumps(dict(name="trial", services=dict(writer=writer, reader=reader),
                                      volumes=volumes)))

    def check_volume():
        names = invoke("docker", "volume", "ls", "-q", "--filter", "label=com.docker.compose.project=trial")
        assert sorted(names.splitlines()) == ["local_cache", "trial_data"], names
        data = json.loads(invoke("docker", "volume", "inspect", "trial_data"))[0]
        assert data["Labels"]["com.docker.compose.volume"] == "data"
        assert data["Labels"]["tier"] == "db=local"

    def execute(service, script):
        return stock("exec", "-T", "--interactive=false", service, "sh", "-ec", script)

    if not resume:
        invoke("docker", "volume", "create", "shared")
        stock("up", "-d")
        check_volume()
        execute("writer", "echo saved >/data/value; echo cache >/cache/value; echo keep >/external/value")
        previous = stock("ps", "-q", "writer")
        stock("up", "-d", "-t", "0", "--force-recreate", "writer")
        assert stock("ps", "-q", "writer") != previous
        assert execute("writer", "cat /data/value /cache/value /external/value").splitlines() == [
            "saved", "cache", "keep"]
        assert execute("reader", "cat /view/value; ! touch /view/forbidden") == "saved"
        invoke("docker", "volume", "rm", "trial_data", fail=True)
        invoke("docker", "volume", "create", "--label", "overwrite=no", "trial_data")
        check_volume()
        invoke("docker", "volume", "create", "--label", "owner=test", "unused")
        invoke("docker", "volume", "rm", "unused")
        stock("down", "-t", "0")
        check_volume()
        print("Verified labeled volume creation, sharing, read-only access and retention")
        return

    check_volume()
    stock("up", "-d")
    assert execute("writer", "cat /data/value /cache/value /external/value").splitlines() == ["saved", "cache", "keep"]
    assert execute("reader", "cat /view/value") == "saved"
    stock("stop", "-t", "0", "writer")
    invoke("docker", "volume", "rm", "local_cache", fail=True)
    stock("down", "-v", "-t", "0")
    assert invoke("docker", "volume", "ls", "-q").splitlines() == ["shared"]
    stock("up", "-d", "writer")
    assert execute("writer", "test ! -e /data/value; test ! -e /cache/value; cat /external/value") == "keep"
    stock("down", "-v", "-t", "0")
    invoke("docker", "volume", "rm", "shared")
    assert not invoke("docker", "volume", "ls", "-q")
    print("Verified Compose volume recovery after VM restart, down -v and external retention")


def docker_compose_bridge(config, stock, invoke, inspect):
    web = dict(image="alpine", command=["sh", "-ec",
        r"while :; do printf 'HTTP/1.0 200 OK\r\nContent-Length: 10\r\n\r\nnetwork-ok' "
        "| nc -l -p 8080 >/dev/null; done"])
    client = dict(image="alpine", command=["sleep", "120"])
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    web["ports"] = [f"127.0.0.1:{port}:8080"]
    project = dict(name="trial", services=dict(web=web, client=client))
    previous = None
    for name in ("trial_default", "local-dev"):
        if previous:
            project["networks"] = {"default": {"name": name}}
        config.write_text(json.dumps(project))
        stock("up", "-d")
        ids = set(stock("ps", "-q").splitlines())
        assert len(ids) == 2
        network = json.loads(invoke("docker", "network", "inspect", name))[0]
        assert network["Name"] == name and network["Driver"] == "bridge"
        assert network["Id"] != previous and len(network["Id"]) == 64
        assert network["Labels"]["com.docker.compose.project"] == "trial"
        assert set(network["Containers"]) == ids
        endpoint = inspect("web")["NetworkSettings"]["Networks"][name]
        assert endpoint["NetworkID"] == network["Id"]
        assert endpoint["IPAddress"] + "/22" == network["Containers"][inspect("web")["Id"]]["IPv4Address"]
        stock("up", "-d")
        assert set(stock("ps", "-q").splitlines()) == ids
        invoke("docker", "network", "rm", name, fail=True)
        invoke("docker", "compose", "-p", "other", "up", "-d", "client", fail=True)
        invoke("docker", "run", "--rm", "--network", "wick", "alpine", "true", fail=True)
        assert stock("exec", "-T", "--interactive=false", "client", "wget", "-T", "3",
                     "-qO-", "http://web:8080/") == "network-ok"
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        try:
            conn.request("GET", "/")
            response = conn.getresponse()
            assert response.status == 200 and response.read() == b"network-ok"
        finally:
            conn.close()
        client_id = inspect("client")["Id"]
        original = inspect("web")["Id"]
        stock("up", "-d", "-t", "0", "--force-recreate", "web")
        assert inspect("client")["Id"] == client_id
        web_id = inspect("web")["Id"]
        assert web_id != original
        stock("up", "-d")
        assert set(stock("ps", "-q").splitlines()) == {web_id, client_id}
        stock("stop", "-t", "0", "web")
        with socket.socket() as blocker:
            blocker.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            blocker.bind(("127.0.0.1", port))
            blocker.listen()
            invoke("docker", "start", web_id, fail=True)
            assert inspect("web")["State"]["Status"] == "exited"
        stock("start", "web")
        assert inspect("web")["Id"] == web_id
        assert stock("exec", "-T", "--interactive=false", "client", "wget", "-T", "3",
                     "-qO-", "http://web:8080/") == "network-ok"
        stock("down", "-t", "0")
        with socket.socket() as client_socket:
            client_socket.settimeout(1)
            assert client_socket.connect_ex(("127.0.0.1", port)) != 0
        assert not invoke("docker", "ps", "-aq")
        invoke("docker", "network", "inspect", name, fail=True)
        assert not invoke("docker", "network", "ls", "-q")
        previous = network["Id"]
    print("Verified Docker Compose default and named bridge DNS, HTTP, inspect and teardown")


def host_pid_services(config, compose, invoke, inspect, phase):
    (config.parent / "host.key").write_text("fixture")
    private = dict(image="alpine", command="sleep 313", pid="private", network_mode="none")
    worker = dict(image="alpine", network_mode="none", pid="host", secrets=["key"],
                  restart="on-failure:2",
                  command=["sh", "-ec", "test -s /run/secrets/key; "
                           "if ! test -f /tmp/started; then touch /tmp/started; exit 3; fi; "
                           "sleep 315 & echo $$! >/tmp/child; wait"],
                  healthcheck=dict(test=["CMD-SHELL", "test -s /tmp/child && test -r /proc/1/status"],
                                   interval="1s", timeout="1s", retries=3))
    project = dict(name="trial", services=dict(private=private, worker=worker),
                   secrets=dict(key=dict(file="host.key")))
    config.write_text(json.dumps(project))
    run = ["docker", "run", "--rm", "--network", "none", "--pid=host"]
    if phase == "denied":
        invoke("docker", "pull", "alpine")
        compose("up", "-d", fail=True)
        invoke(*run, "alpine", "true", fail=True)
        assert not invoke("docker", "ps", "-aq")
        return
    if phase == "direct":
        assert invoke(*run, "alpine", "cat", "/proc/1/comm").strip() == "init"
        invoke(*run, "--privileged", "alpine", "true", fail=True)
        assert not invoke("docker", "ps", "-aq")
        print("Verified explicit Docker host PID access without privileged mode")
        return
    compose("-p", "other", "up", "-d", fail=True)
    invoke(*run, "alpine", "true", fail=True)
    assert not invoke("docker", "ps", "-aq")
    compose("up", "-d")

    def worker_exec(*args):
        return compose("exec", "worker", *args).strip()

    def wait_ready():
        for _ in range(120):
            row = inspect("worker")
            if row["State"]["Health"]["Status"] == "healthy":
                assert row["RestartCount"] == 1
                assert row["HostConfig"]["PidMode"] == "host"
                return int(worker_exec("cat", "/tmp/child"))
            time.sleep(0.05)
        raise AssertionError(row)

    child = wait_ready()
    worker_pid = inspect("worker")["State"]["Pid"]
    private_pid = inspect("private")["State"]["Pid"]
    assert worker_pid > 1 and private_pid > 1
    assert worker_exec("cat", f"/proc/{private_pid}/comm") == "sleep"
    assert worker_exec("cat", f"/proc/{worker_pid}/comm") == "sh"
    assert worker_exec("cat", "/proc/1/comm") == "init"
    assert compose("exec", "private", "cat", "/proc/1/comm").strip() == "sleep"
    assert worker_exec("readlink", "/proc/self/ns/pid") != compose(
        "exec", "private", "readlink", "/proc/self/ns/pid").strip()
    assert "sleep 313" in worker_exec("ps", "-o", "args")
    assert compose("up", "-d").count("keep ") == 2
    # Exec descendants are also adopted by guest init. They must disappear
    # while the main workload is alive, not just when its cgroup is killed.
    orphan = int(worker_exec("sh", "-ec", "sleep 0.1 </dev/null >/dev/null 2>&1 & echo $!"))
    for _ in range(40):
        if worker_exec("sh", "-c", f"test -e /proc/{orphan} && echo found || echo gone") == "gone":
            break
        time.sleep(0.05)
    else:
        raise AssertionError("unreaped exec orphan")
    compose("restart", "-t", "0", "worker")
    assert wait_ready() != child
    new_pid = inspect("worker")["State"]["Pid"]
    assert new_pid > 1 and new_pid != worker_pid
    worker_exec("test", "!", "-e", f"/proc/{worker_pid}")
    worker_exec("test", "!", "-e", f"/proc/{child}")
    compose("stop", "-t", "0", "worker")
    assert inspect("worker")["State"]["Pid"] == 0
    compose("start", "worker")
    assert wait_ready() > 1
    assert worker_exec("cat", "/run/secrets/key") == "fixture"
    assert inspect("private")["State"]["Running"]
    compose("down", "-t", "0")
    assert not invoke("docker", "ps", "-aq")
    print("Verified guest-wide process visibility, private siblings, retries and orphan reaping")


def ipc_services(config, compose, inspect):
    services = {
        "owner": dict(ipc="shareable", shm_size="8m"),
        "reader": dict(ipc="service:owner"),
        "private": dict(ipc="private"),
    }
    for service in services.values():
        service.update(image="alpine", command="sleep 300")
    config.write_text(json.dumps(dict(name="trial", services=services)))

    def ns(service, kind):
        return compose("exec", service, "readlink", "/proc/self/ns/" + kind).strip()

    for _ in range(2):
        compose("up", "-d")
        assert ns("owner", "ipc") == ns("reader", "ipc") != ns("private", "ipc")
        assert ns("owner", "pid") != ns("reader", "pid")
        assert ns("owner", "mnt") != ns("reader", "mnt")
        host = inspect("reader")["HostConfig"]
        assert host["IpcMode"] == "container:" + inspect("owner")["Id"], host
        assert host["ShmSize"] == 8 << 20, host
        compose("exec", "owner", "test", "!", "-e", "/dev/shm/marker")
        compose("exec", "owner", "sh", "-ec", "echo shared >/dev/shm/marker")
        assert compose("exec", "reader", "cat", "/dev/shm/marker").strip() == "shared"
        compose("exec", "private", "test", "!", "-e", "/dev/shm/marker")
        compose("down", "-t", "0")
    print("Verified IPC namespaces, shared memory, private siblings and slot reuse")


def pid_services(config, compose, invoke, inspect):
    owner = dict(image="alpine", command="sleep 300")
    (config.parent / "side.key").write_text("trial")
    side = dict(image="alpine", pid="service:owner", secrets=["key"],
                restart="on-failure:2",
                command=["sh", "-ec", "test -s /run/secrets/key; "
                         "if ! test -f /tmp/first; then touch /tmp/first; exit 5; fi; "
                         "sleep 301 & echo $$! >/tmp/child; wait"])
    other = dict(image="alpine", command="sleep 302")
    project = dict(name="trial", services=dict(side=side, owner=owner, other=other),
                   secrets=dict(key=dict(file="side.key")))

    def save():
        config.write_text(json.dumps(project))

    def namespace(name):
        return compose("exec", name, "readlink", "/proc/self/ns/pid").strip()

    def check():
        for _ in range(80):
            row = inspect("side")
            if row["RestartCount"] and not row["State"]["Restarting"]:
                break
            time.sleep(0.05)
        assert row["RestartCount"] == 1 and row["State"]["Running"], row
        assert inspect("side")["HostConfig"]["PidMode"] == "container:" + inspect("owner")["Id"]
        shared = namespace("side")
        assert shared.startswith("pid:[") and shared == namespace("owner")
        assert shared != namespace("other")
        assert compose("exec", "side", "cat", "/proc/1/comm") == "sleep\n"
        compose("exec", "owner", "test", "!", "-e", "/tmp/child")
        child = int(compose("exec", "side", "cat", "/tmp/child"))
        assert child > 1
        assert compose("exec", "owner", "cat", f"/proc/{child}/comm") == "sleep\n"
        return child

    save()
    plan = compose("plan")
    assert plan.index("start owner") < plan.index("create side"), plan
    compose("up", "-d")
    child = check()
    assert compose("up", "-d").count("keep ") == 3
    before = [inspect(s)["Id"] for s in ("owner", "side", "other")]
    compose("restart", "-t", "0", "side")
    assert check() != child
    compose("exec", "owner", "sh", "-ec",
            f"test ! -e /proc/{child}/status || grep -q zombie /proc/{child}/status")
    owner["command"] = "sleep 303"
    save()
    compose("up", "-d", "-t", "0")
    check()
    after = [inspect(s)["Id"] for s in ("owner", "side", "other")]
    assert before[0] != after[0] and before[1] != after[1] and before[2] == after[2]
    compose("stop", "-t", "0", "owner")
    for _ in range(80):
        if not inspect("side")["State"]["Running"]:
            break
        time.sleep(0.05)
    else:
        raise AssertionError("joiner survived namespace init")
    assert inspect("other")["State"]["Running"]
    compose("down", "-t", "0")
    assert not invoke("docker", "ps", "-aq")
    # An owner exit must cancel a delayed retry, even when no sidecar
    # process is alive for the kernel to kill.
    side.update(restart="always", command="false")
    save()
    compose("up", "-d")
    for _ in range(120):
        row = inspect("side")
        if row["State"]["Restarting"] and row["RestartCount"] >= 4:
            break
        time.sleep(0.04)
    else:
        raise AssertionError(row)
    compose("stop", "-t", "0", "owner")
    for _ in range(50):
        row = inspect("side")
        if row["State"]["Status"] == "exited":
            break
        time.sleep(0.04)
    else:
        raise AssertionError(row)
    compose("down", "-t", "0")
    print("Verified shared PID visibility, private roots, descendant cleanup and owner replacement")


def identities(root, config, compose, invoke, inspect):
    reader = dict(image="alpine", user="12345:23456", volumes=["./src:/app:ro"],
                  command=["sh", "-ec", "touch /tmp/owned; exec sleep 300"],
                  healthcheck=dict(test=["CMD-SHELL", "test \"$$(id -u):$$(id -g)\" = 12345:23456"],
                                   interval="1s", timeout="1s", retries=3))
    writer = dict(image="alpine", user="nobody:nobody", volumes=["./src:/app"],
                  command="sleep 300")
    # Reuse the pinned Alpine layers with a different OCI default user.
    store = root / "store"

    def blob(digest):
        return store / digest.removeprefix("sha256:")

    def save(value):
        data = json.dumps(value).encode()
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        blob(digest).write_bytes(data)
        return digest, len(data)

    manifest = json.loads(blob((store / "ref-alpine@latest").read_text()).read_bytes())
    descriptor = manifest["config"]
    image = json.loads(blob(descriptor["digest"]).read_bytes())
    image["config"]["User"] = "nobody"
    descriptor["digest"], descriptor["size"] = save(image)
    (store / "ref-userimage@latest").write_text(save(manifest)[0])
    mirror = dict(image="userimage", command="sleep 300", volumes=["./src:/app:ro"])
    services = dict(reader=reader, writer=writer, mirror=mirror)
    config.write_text(json.dumps(dict(name="trial", services=services)))
    compose("up", "-d")
    assert inspect("reader")["Config"]["User"] == "12345:23456"
    assert inspect("writer")["Config"]["User"] == "nobody:nobody"
    for _ in range(50):
        if inspect("reader")["State"]["Health"]["Status"] == "healthy":
            break
        time.sleep(0.1)
    else:
        raise AssertionError(inspect("reader"))
    assert compose("exec", "reader", "stat", "-c", "%u:%g", "/tmp/owned") == "12345:23456\n"
    assert compose("exec", "writer", "id", "-u") == "65534\n"
    compose("exec", "writer", "sh", "-ec", "echo shared >/app/shared")
    assert (root / "src/shared").read_text() == "shared\n"
    assert compose("exec", "reader", "cat", "/app/shared") == "shared\n"
    compose("exec", "reader", "touch", "/app/denied", fail=True)
    assert inspect("mirror")["Config"]["User"] == "nobody"
    assert compose("exec", "mirror", "id", "-u") == "65534\n"
    compose("exec", "mirror", "touch", "/app/denied", fail=True)
    assert not (root / "src/denied").exists()
    compose("restart", "-t", "0", "writer")
    compose("exec", "writer", "touch", "/app/active")
    assert compose("exec", "reader", "cat", "/app/shared") == "shared\n"
    original = inspect("reader")["Id"]
    mirror["user"] = "daemon"
    previous = inspect("mirror")["Id"]
    config.write_text(json.dumps(dict(name="trial", services=services)))
    compose("up", "-d", "-t", "0")
    assert inspect("reader")["Id"] == original
    assert inspect("mirror")["Id"] != previous
    assert compose("exec", "mirror", "id", "-g") == "2\n"
    compose("restart", "-t", "0", "mirror")
    assert compose("exec", "mirror", "id", "-u") == "2\n"
    compose("stop", "-t", "0", "writer")
    assert compose("exec", "reader", "cat", "/app/shared") == "shared\n"
    compose("down", "-t", "0")
    for user in ("0", "root", "100:0", "missing-user", "101:missing-group"):
        invoke("docker", "run", "--rm", "--network", "none", "--user", user,
               "alpine", "true", fail=True)
    assert invoke("docker", "run", "--rm", "--network", "none", "--user", "123:456",
                  "alpine", "id", "-g") == "456\n"
    print("Verified non-root launch, health, exec, restart, ownership and shared project grants")


def networks(root, config, compose, invoke, inspect):
    bridge = {"default": {"name": "team.local"}}
    app = dict(image="alpine", command=["sh", "-ec",
               "while :; do printf 'HTTP/1.0 200 OK\\r\\nContent-Length: 6\\r\\n\\r\\nready\\n' "
               "| nc -l -p 8080 >/dev/null; done"],
               extra_hosts=["local.test=127.0.0.1", "v6:[::1]", "mac.test:host-gateway"])
    project = dict(name="trial", services=dict(api=app), networks=bridge)
    config.write_text(json.dumps(project))
    compose("up", "-d")
    original = inspect("api")
    assert original["HostConfig"]["NetworkMode"] == "team.local"
    assert original["NetworkSettings"]["Networks"]["team.local"]["IPAddress"].startswith("10.74.")
    assert sorted(original["HostConfig"]["ExtraHosts"]) == [
        "local.test:127.0.0.1", "mac.test:host-gateway", "v6:::1"]
    hosts = compose("exec", "api", "cat", "/etc/hosts")
    assert "10.74.0.1\tmac.test" in hosts and "::1\tv6" in hosts
    assert compose("exec", "api", "wget", "-qO-", "http://local.test:8080/") == "ready\n"
    app["extra_hosts"] = {"v6": "::1", "local.test": "127.0.0.1", "mac.test": "host-gateway"}
    config.write_text(json.dumps(project))
    assert compose("plan") == "keep api\n"
    compose("restart", "-t", "0", "api")
    assert compose("exec", "api", "cat", "/etc/hosts") == hosts

    # Verify the bridge gateway is not a transparent Mac loopback proxy.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        address = listener.getsockname()
        with socket.create_connection(address, timeout=1), listener.accept()[0]:
            pass
        compose("exec", "api", "nc", "-w", "1", "mac.test", str(address[1]), fail=True)
        assert not select.select([listener], [], [], 0.1)[0]

    other = root / "peer.yml"
    args = ("-f", other.name)
    peer = dict(image="alpine", command="sleep 300")
    other.write_text(json.dumps(dict(name="second", services=dict(worker=peer))))
    compose(*args, "up", "-d", fail=True)
    other.write_text(json.dumps(dict(name="second", networks=bridge, services=dict(api=peer))))
    compose(*args, "up", "-d", fail=True)
    assert len(invoke("docker", "ps", "-aq").splitlines()) == 1
    other.write_text(json.dumps(dict(name="second", networks=bridge, services=dict(worker=peer))))
    compose(*args, "up", "-d")
    assert compose(*args, "exec", "worker", "wget", "-qO-", "http://api:8080/") == "ready\n"
    project["networks"] = {"default": {"name": "different"}}
    config.write_text(json.dumps(project))
    compose("up", "-d", fail=True)
    assert inspect("api")["Id"] == original["Id"]
    compose(*args, "down", "-t", "0")
    compose("up", "-d", "-t", "0")
    changed = inspect("api")
    assert changed["Id"] != original["Id"]
    assert changed["HostConfig"]["NetworkMode"] == "different"
    app["extra_hosts"]["new.test"] = "192.0.2.45"
    config.write_text(json.dumps(project))
    compose("up", "-d", "-t", "0")
    assert inspect("api")["Id"] != changed["Id"]
    assert "192.0.2.45\tnew.test" in compose("exec", "api", "cat", "/etc/hosts")
    compose("down", "-t", "0")
    invoke("docker", "run", "--rm", "--network", "none", "--add-host", "test:127.0.0.1",
           "alpine", "grep", "test", "/etc/hosts")
    print("Verified named network sharing, isolation, DNS, host mappings and Mac loopback boundary")


def labels(root, config, compose, invoke, inspect):
    primary = root / "app.labels"
    extra = root / "dev.labels"
    primary.write_text("tier=api\nowner=first\nmode=from-file\n")
    extra.write_text("owner=second\n")
    metadata = '[{"source":"test","service":"api"}]'
    base = dict(image="alpine", command="sleep 300")
    app = dict(base, label_file=[primary.name, extra.name],
               labels={"mode": "local", "com.datadoghq.ad.logs": metadata})
    config.write_text(json.dumps(dict(name="trial", services=dict(app=app, db=base))))
    compose("up", "-d")
    original = inspect("app")
    db = inspect("db")["Id"]
    actual = original["Config"]["Labels"]
    assert actual["com.docker.compose.service"] == "app"
    assert actual["com.docker.compose.project.config_files"] == str(config.resolve())
    assert actual["com.docker.compose.project.working_dir"] == str(config.resolve().parent)
    projects = json.loads(compose("ls", "--format=json", "--filter=name=^trial$"))
    assert len(projects) == 1 and projects[0]["ConfigFiles"] == str(config.resolve()), projects
    assert actual["com.datadoghq.ad.logs"] == metadata
    assert actual["mode"] == "local" and actual["owner"] == "second"
    assert actual["tier"] == "api"
    assert "trial-app-1:second" in invoke("docker", "ps", "--format",
                                         '{{.Names}}:{{.Label "owner"}}').splitlines()
    primary.write_text("mode=masked\nowner=masked\ntier=api\n")
    assert compose("plan", "app") == "keep app\n"
    compose("restart", "-t", "0", "app")
    assert inspect("app")["Config"]["Labels"] == actual
    extra.write_text("com.docker.compose.service=fake\n")
    compose("up", "-d", fail=True)
    assert inspect("app")["Id"] == original["Id"]
    extra.write_text("owner=third\n")
    compose("up", "-d", "-t", "0")
    changed = inspect("app")
    assert changed["Id"] != original["Id"] and inspect("db")["Id"] == db
    assert changed["Config"]["Labels"]["owner"] == "third"
    extra.unlink()
    compose("up", "-d", fail=True)
    assert inspect("app")["Id"] == changed["Id"]
    compose("down", "-t", "0")
    config.write_text(json.dumps(dict(name="trial", services=dict(app=base))))
    compose("up", "-d")
    assert "tier" not in inspect("app")["Config"]["Labels"]
    compose("down", "-t", "0")
    invoke("docker", "create", "--network", "none", "--label",
           "com.docker.compose.project=forged", "alpine", "true", fail=True)
    direct = invoke("docker", "create", "--network", "none", "--label",
                    "tier=standalone", "alpine", "true").strip()
    assert json.loads(invoke("docker", "inspect", direct))[0]["Config"]["Labels"] == {
        "tier": "standalone"
    }
    invoke("docker", "rm", direct)
    print("Verified label precedence, list, inspect, restart, replacement and slot reuse")


def overrides(root, config, compose, inspect):
    config.write_text("""name: trial
x-base: &base
  image: alpine
  command: sleep 300
  environment: &env {MODE: base, KEEP: one}
services:
  db: *base
  app:
    <<: *base
    depends_on: [db]
    command: exit 1
    environment: {<<: *env, MODE: initial}
    volumes: ["./not-exported:/workspace"]
""")
    local = root / "compose.override.yaml"
    local.write_text("""services:
  app:
    command: sleep 300
    environment: {MODE: local}
    volumes: ["./src:/workspace:ro"]
""")
    (root / "src" / "layer").write_text("from-base-directory")
    compose("up", "-d")
    original = {key: inspect(key)["Id"] for key in ("db", "app")}
    assert compose("exec", "app", "cat", "/workspace/layer") == "from-base-directory"
    assert compose("exec", "app", "printenv", "MODE") == "local\n"
    assert compose("exec", "app", "printenv", "KEEP") == "one\n"
    assert compose("exec", "db", "printenv", "MODE") == "base\n"
    assert compose("-f", config.name, "config", "--services").splitlines() == ["db", "app"]
    local.unlink()
    directory = root / "overrides"
    directory.mkdir()
    override = directory / "local.yml"
    override.write_text("""services:
  app:
    command: [sleep, "300"]
    environment: [KEEP=one, MODE=local]
    volumes: ["./src:/workspace:ro"]
""")
    args = ("-f", config.name, "--file", "overrides/local.yml")
    assert compose(*args, "plan") == "keep db\nkeep app\n"
    warm_ms = []
    for _ in range(5):
        start = time.monotonic_ns()
        compose(*args, "up", "-d")
        warm_ms.append((time.monotonic_ns() - start) / 1e6)
    assert all(inspect(k)["Id"] == v for k, v in original.items())
    extra = directory / "last.yml"
    extra.write_text("services: {app: {env_file: missing.env}}")
    args += ("-f", "overrides/last.yml")
    compose(*args, "up", "-d", fail=True)
    assert all(inspect(k)["Id"] == v for k, v in original.items())
    extra.write_text("services: {app: {environment: {MODE: changed}}}")
    start = time.monotonic_ns()
    compose(*args, "up", "-d", "-t", "0")
    edit_ms = (time.monotonic_ns() - start) / 1e6
    assert inspect("db")["Id"] == original["db"]
    assert inspect("app")["Id"] != original["app"]
    assert compose("exec", "app", "printenv", "MODE") == "changed\n"
    compose(*args, "down", "-t", "0")
    print("Verified automatic overrides, stable plans, failed preflight and isolated replacement")
    print(f"Override up median of 5 warm calls {sorted(warm_ms)[2]:.2f} ms, one edit {edit_ms:.2f} ms")


def inheritance(root, config, compose, inspect):
    templates = root / "templates"
    templates.mkdir()
    (templates / "shared.env").write_text("FROM_FILE=external\n")
    (root / "src" / "inherited").write_text("shared source")
    parent = templates / "parent.yaml"
    parent.write_text("""services:
  shared:
    image: alpine
    command: sleep 300
    env_file: shared.env
    environment: {MODE: inherited}
    volumes: ["../src:/project:ro"]
  web: {extends: shared, labels: [tier=web]}
""")
    config.write_text("""name: trial
services:
  api: {extends: {file: templates/parent.yaml, service: web}}
  worker:
    extends: {file: templates/parent.yaml, service: shared}
    environment: {MODE: worker}
""")
    compose("up", "-d")
    ids = {s: inspect(s)["Id"] for s in ("api", "worker")}
    assert inspect("api")["Config"]["Labels"]["tier"] == "web"
    for service, mode in (("api", "inherited"), ("worker", "worker")):
        assert compose("exec", service, "printenv", "MODE", "FROM_FILE") == f"{mode}\nexternal\n"
        assert compose("exec", service, "cat", "/project/inherited") == "shared source"
    assert compose("plan").count("keep ") == 2
    previous = parent.read_text()
    parent.write_text("services: {shared: {extends: web}, web: {extends: shared}}")
    compose("up", "-d", fail=True)
    assert all(inspect(s)["Id"] == old for s, old in ids.items())
    parent.write_text(previous.replace("MODE: inherited", "MODE: edited"))
    compose("up", "-d", "-t", "0")
    assert inspect("worker")["Id"] == ids["worker"]
    assert inspect("api")["Id"] != ids["api"]
    assert compose("exec", "api", "printenv", "MODE") == "edited\n"
    compose("down", "-t", "0")
    print("Verified inherited mounts, environment, labels, cycle rejection and selective replacement")


def includes(root, config, compose, inspect):
    lib = root / "subproject"
    lib.mkdir()
    (lib / "key").write_text("included")
    (lib / ".env").write_text("WICK_TEST_INCLUDE=initial\n")
    (lib / "data.yaml").write_text("""services:
  store:
    image: alpine
    command: sleep 300
    environment: [WICK_TEST_INCLUDE]
    volumes: ["../src:/app:ro", "shared:/data"]
    secrets: [token]
secrets: {token: {file: key}}
volumes: {shared: {}}
""")
    child = lib / "compose.yaml"
    child.write_text("include: [data.yaml]")
    config.write_text("""name: trial
include: [subproject/compose.yaml]
services:
  app:
    image: alpine
    command: sleep 300
    depends_on: [store]
    volumes: ["shared:/view:ro"]
""")
    compose("up", "-d", "app")
    ids = {s: inspect(s)["Id"] for s in ("app", "store")}
    assert compose("exec", "store", "printenv", "WICK_TEST_INCLUDE") == "initial\n"
    assert compose("exec", "store", "cat", "/run/secrets/token") == "included"
    (root / "src" / "include.txt").write_text("mounted")
    compose("exec", "store", "cp", "/app/include.txt", "/data/record")
    assert compose("exec", "app", "cat", "/view/record") == "mounted"
    child.write_text("include: [../compose.yaml]")
    compose("up", "-d", fail=True)
    assert all(inspect(s)["Id"] == old for s, old in ids.items())
    child.write_text("include: [data.yaml]")
    (lib / ".env").write_text("WICK_TEST_INCLUDE=edited\n")
    compose("up", "-d", "-t", "0")
    assert inspect("app")["Id"] == ids["app"]
    assert inspect("store")["Id"] != ids["store"]
    assert compose("exec", "store", "printenv", "WICK_TEST_INCLUDE") == "edited\n"
    assert compose("exec", "store", "cat", "/data/record") == "mounted"
    compose("down", "-t", "0")
    print("Verified nested includes, shared volumes, secrets and isolated environment changes")


def multi_mount(root, config, compose, invoke, inspect):
    src = root / "src"
    deps = src / "node_modules"
    deps.mkdir()
    (deps / "hidden").write_text("host")
    (src / "output").mkdir()
    (src / "app.ini").write_text("initial")
    (src / "link").symlink_to(root / "compose.yaml")
    mounts = [
        dict(type="volume", source="deps", target="/app/node_modules", volume=dict(nocopy=True)),
        dict(type="bind", source="./src/app.ini", target="/etc/app.ini", read_only=True),
        dict(type="bind", source="./src", target="/app", read_only=True,
             bind=dict(create_host_path=False)),
        "./src/output:/out",
        "cache:/cache",
        "cache:/mirror:ro",
    ]
    app = dict(image="alpine", command="sleep 300", volumes=mounts)
    project = dict(name="trial", services=dict(app=app), volumes=dict(deps={}, cache={}))
    container = "trial-app-1"

    def save():
        config.write_text(json.dumps(project))

    def run(cmd, fail=False):
        return invoke("docker", "exec", container, "sh", "-ec", cmd, fail=fail)

    def start():
        save()
        compose("up", "-d")
        assert run("echo ready") == "ready\n"

    start()
    row = inspect("app")
    actual = {m["Destination"]: m for m in row["Mounts"]}
    assert set(actual) == {"/app", "/app/node_modules", "/out", "/etc/app.ini", "/cache", "/mirror"}
    assert actual["/etc/app.ini"]["Source"] == str(src / "app.ini")
    assert not actual["/app"]["RW"] and actual["/app/node_modules"]["RW"]
    assert actual["/mirror"]["Name"] == "trial_cache" and not actual["/mirror"]["RW"]
    assert compose("up", "-d") == "keep app\n"
    assert run("cat /etc/app.ini") == "initial"
    (src / "app.ini").write_text("edited")
    assert run("cat /etc/app.ini") == "edited"
    run("test ! -e /app/node_modules/hidden; echo saved >/app/node_modules/package")
    run("echo cache >/cache/test; echo output >/out/result")
    assert run("cat /mirror/test") == "cache\n"
    assert (src / "output/result").read_text() == "output\n"
    assert not (deps / "package").exists()
    for path in ("/mirror/test", "/etc/app.ini", "/app/output/result"):
        run("echo denied >" + path, fail=True)
    for source in ("./src/link", "./src/missing", "./src2/app.ini"):
        mounts[1]["source"] = source
        save()
        compose("up", "-d", fail=True)
        assert inspect("app")["Id"] == row["Id"]
    mounts[1]["source"] = "./src/app.ini"
    save()
    invoke("docker", "restart", "-t", "0", container)
    assert run("cat /app/node_modules/package /mirror/test") == "saved\ncache\n"
    invoke("docker", "stop", "-t", "0", container)
    for volume in ("trial_cache", "trial_deps"):
        invoke("docker", "volume", "rm", volume, fail=True)
    compose("down", "-t", "0")
    # Fail guest setup after some of the mounts are already attached.
    # A missing nested destination must never create a host directory.
    mounts[0]["target"] = "/app/missing"
    save()
    compose("up", "-d")
    assert invoke("docker", "wait", container).strip() == "126"
    assert not (src / "missing").exists()
    compose("down", "-t", "0")
    mounts[0]["target"] = "/app/node_modules"
    start()
    assert run("cat /app/node_modules/package /mirror/test") == "saved\ncache\n"
    compose("down", "-t", "0")
    for volume in ("trial_cache", "trial_deps"):
        invoke("docker", "volume", "rm", volume)
    # Stock Engine clients must pass the pinned-export checks independently.
    for source in (src / "link", src / "missing", root / "compose.yaml"):
        invoke("docker", "create", "-v", f"{source}:/etc/config:ro", "alpine", "true", fail=True)
    invoke("docker", "run", "--rm", "-v", f"{src}:/app:ro", "--mount", "type=volume,source=cli_cache,target=/app/node_modules,volume-nocopy",
           "--mount", f"type=bind,source={src / 'app.ini'},target=/etc/app.ini,readonly",
           "alpine", "sh", "-ec", "test -f /etc/app.ini; touch /app/node_modules/cli")
    assert not (deps / "cli").exists()
    invoke("docker", "volume", "rm", "cli_cache")
    # Alpine ships /usr/bin/env as a BusyBox link. Hide /usr behind a
    # writable host bind and mount a volume at its missing bin directory.
    tool_dir = src / "tools"
    tool_dir.mkdir()
    invoke("docker", "run", "--rm", "-v", f"{tool_dir}:/usr",
           "-v", "cli_tools:/usr/bin", "alpine", "/bin/sh", "-ec", "/usr/bin/env /bin/true")
    # A second target must not merge additional image files into the volume.
    invoke("docker", "run", "--rm", "-v", "cli_tools:/usr/sbin:ro", "alpine",
           "/bin/sh", "-ec", "test -L /usr/sbin/env; test ! -L /usr/sbin/crond")
    assert not list((tool_dir / "bin").iterdir())
    invoke("docker", "volume", "rm", "cli_tools")
    print("Verified nested mounts, file edits, permissions, restart, partial setup and cleanup")


def exercise(wick, root, host, mode, stage, phase=None):
    env = dict(PATH=os.environ["PATH"], HOME=str(root), DOCKER_HOST=host,
               DOCKER_CONFIG=str(root / "config"))

    if phase == "cold":
        invoke_builder = ["docker", "buildx", "create", "--driver", "remote", "--name", "trial",
                          f"unix://{root / 'buildkit.sock'}"]
        subprocess.run(invoke_builder, cwd=root, env=env, check=True, timeout=20)
        env["BUILDX_BUILDER"] = "trial"

    def invoke(*args, fail=False):
        p = subprocess.run(args, cwd=root, env=env, text=True, capture_output=True,
                           timeout=180 if phase else 60)
        if (p.returncode != 0) != fail or p.returncode < 0:
            raise RuntimeError(args, p.returncode, p.stdout, p.stderr)
        return p.stdout

    def compose(*args, **kwargs):
        return invoke(wick, "compose", *args, **kwargs)

    def inspect(service):
        return json.loads(invoke("docker", "inspect", f"trial-{service}-1"))[0]

    def fetch():
        for _ in range(40):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
            try:
                conn.request("GET", "/")
                response = conn.getresponse()
                if response.status == 200 and response.read(32) == b"kept\n":
                    return
            except (OSError, http.client.HTTPException):
                pass
            finally:
                conn.close()
            time.sleep(0.05)
        print(invoke("docker", "ps", "-a"), flush=True)
        for svc in ("db", "web"):
            subprocess.run(["docker", "logs", f"trial-{svc}-1"], env=env)
        raise RuntimeError("private backend did not respond")

    config = root / "compose.yaml"
    if phase in ("stock", "stock-resume"):
        return docker_compose_services(config, invoke, inspect, phase == "stock-resume")
    if phase in ("denied", "project", "direct"):
        return host_pid_services(config, compose, invoke, inspect, phase)
    if phase:
        if phase == "reuse":
            return reuse_application(compose, invoke)
        return application(root, config, compose, invoke, inspect, cold=True)
    if mode == "slots=3":
        if not (root / "store/ref-alpine@latest").exists():
            invoke("docker", "pull", "alpine")
        application(root, config, compose, invoke, inspect)
        pid_services(config, compose, invoke, inspect)
        ipc_services(config, compose, inspect)
        policies(config, compose, invoke, inspect)
        identities(root, config, compose, invoke, inspect)
        networks(root, config, compose, invoke, inspect)
        labels(root, config, compose, invoke, inspect)
        overrides(root, config, compose, inspect)
        inheritance(root, config, compose, inspect)
        includes(root, config, compose, inspect)
        commands(wick, config, env, compose, invoke, inspect)
        profiles(config, compose, inspect)
        multi_mount(root, config, compose, invoke, inspect)
        # Terminate the VM with a retry deadline outstanding. Exercise the
        # stock CLI path independently of Compose container creation.
        cid = invoke("docker", "run", "-d", "--network", "none", "--restart", "always",
                     "alpine", "false").strip()
        for _ in range(100):
            row = json.loads(invoke("docker", "inspect", cid))[0]
            if row["State"]["Restarting"] and row["RestartCount"] >= 4:
                return
            time.sleep(0.04)
        raise AssertionError(row)
    if mode == "slots=12":
        # Reuse verified layer bytes. JSON whitespace gives each local image
        # a distinct manifest digest without fetching unrelated registries.
        store = root / "store"
        ref = (store / "ref-alpine@latest").read_text().removeprefix("sha256:")
        manifest = (store / ref).read_bytes()
        for i in range(1, 35):
            data = manifest + b" " * i
            digest = hashlib.sha256(data).hexdigest()
            (store / digest).write_bytes(data)
            (store / f"ref-local{i}@latest").write_text("sha256:" + digest)
        (store / "ref-alias@latest").write_bytes((store / "ref-local33@latest").read_bytes())
        (store / "ref-broken@latest").write_text("sha256:" + "0" * 64)
        command = ["sh", "-ec", "trap 'exit 0' TERM; sleep 600 & wait"]

        def project(images, chained=False):
            services = {}
            for i, image in enumerate(images):
                service = dict(image=image, command=command)
                if chained and i:
                    service["depends_on"] = [f"job{i - 1}"]
                services[f"job{i}"] = service
            config.write_text(json.dumps(dict(name="trial", services=services)))

        project(["local33", "alias", "broken", "local34"])
        compose("up", "-d", fail=True)
        assert not invoke("docker", "ps", "-aq"), "failed batch leaked containers"
        assert len(list(stage.glob("wick-base*"))) == 2
        project(["local33", "alias", "local34"])
        assert compose("up", "-d").count("start ") == 3
        assert compose("ps").count("running") == 3
        print("Verified shared preparation, partial failure rollback and retry")
        assert compose("down").count("remove ") == 3
        # Force a start failure after both creates succeed.
        with socket.socket() as busy:
            busy.bind(("127.0.0.1", 0))
            busy.listen()
            project(["local33", "local34"])
            data = json.loads(config.read_text())
            data["services"]["job0"]["ports"] = [f"127.0.0.1:{busy.getsockname()[1]}:8080"]
            config.write_text(json.dumps(data))
            compose("up", "-d", fail=True)
            assert not invoke("docker", "ps", "-aq"), "failed start leaked siblings"

        # Alternate order in each pair. Every launch uses four fresh digests.
        for trial, chained in enumerate((True, False, False, True) * 2):
            offset = 1 + 4 * trial
            project([f"local{i}" for i in range(offset, offset + 4)], chained)
            start = time.monotonic()
            assert compose("up", "-d").count("start ") == 4
            elapsed = time.monotonic() - start
            assert compose("up", "-d").count("keep ") == 4
            for i in range(4):
                assert invoke("docker", "exec", f"trial-job{i}-1", "echo", "ok") == "ok\n"
            assert compose("down").count("remove ") == 4
            print(f"Four distinct manifests, chained={chained}, initial up {elapsed:.3f}s")

        return None
    if mode not in ("pair", "slots=1", "slots=2"):
        count = int(mode.split("=")[1])
        # PID 1 must handle TERM so down doesn't spend two seconds per service.
        command = ["sh", "-ec", "trap 'exit 0' TERM; sleep 600 & wait"]
        services = {f"s{i:02}": dict(image="alpine", command=command)
                    for i in range(count)}
        last = f"s{count - 1:02}"
        project = dict(name="trial", services=services)
        config.write_text(json.dumps(project))
        start = time.monotonic()
        assert compose("up", "-d").count("start ") == count
        elapsed = time.monotonic() - start
        archive, = stage.glob("wick-base*")
        initial = archive.stat()
        assert not initial.st_mode & 0o222
        assert compose("ps").count("running") == count
        assert len(invoke("docker", "ps", "-q").splitlines()) == count
        if count == 32:
            names = {f"trial-{service}-1" for service in services}
            stats = invoke("docker", "stats", "--no-stream", "--format", "{{json .}}", *sorted(names))
            rows = [json.loads(line) for line in stats.splitlines()]
            assert len(rows) == count and {row["Name"] for row in rows} == names
            assert all(int(row["PIDs"]) > 0 for row in rows)
        assert compose("up", "-d").count("keep ") == count
        first = inspect("s00")["Id"]
        target = inspect(last)["Id"]
        assert invoke("docker", "exec", target, "echo", last).strip() == last
        assert f"10.74.0.{count + 1}" in invoke("docker", "exec", first, "nslookup", last)
        if count == 32:
            reading = json.loads(compose("stats", "--no-stream", "--format=json", "s00"))
            received, sent = reading["NetIO"].split(" / ")
            assert received != "0B" and sent != "0B", reading
        invoke("docker", "create", "--name", "extra", "alpine", "true", fail=True)
        invoke("docker", "exec", first, "sh", "-ec", "echo first >/tmp/private")
        invoke("docker", "exec", target, "sh", "-ec", "test ! -e /tmp/private; echo last >/tmp/private")
        assert invoke("docker", "exec", first, "cat", "/tmp/private") == "first\n"
        services[last]["environment"] = {"REPLACED": "yes"}
        config.write_text(json.dumps(project))
        changed = compose("up", "-d")
        assert changed.count("keep ") == count - 1 and f"start {last}\n" in changed
        replacement = inspect(last)["Id"]
        assert inspect("s00")["Id"] == first and replacement != target
        invoke("docker", "exec", replacement, "sh", "-ec", "test ! -e /tmp/private")
        assert invoke("docker", "exec", first, "cat", "/tmp/private") == "first\n"
        invoke("docker", "inspect", target, fail=True)
        assert compose("down").count("remove ") == count
        assert not invoke("docker", "ps", "-aq")
        if count == 4:
            attached_runs(env, invoke, "Wick streaming capacity=" in (root / "vm.log").read_text())
        start = time.monotonic()
        assert compose("up", "-d").count("start ") == count
        warm = time.monotonic() - start
        assert list(stage.glob("wick-base*")) == [archive]
        assert archive.stat().st_ino == initial.st_ino
        print(f"Verified {count} slots, initial up {elapsed:.3f}s, warm up {warm:.3f}s")
        return None
    if mode == "slots=1":
        compose("up", "-d", fail=True)
        assert not invoke("docker", "ps", "-aq")
        data = json.loads(config.read_text())
        del data["services"]["web"]
        config.write_text(json.dumps(data))
        assert compose("up", "-d") == "create db\nstart db\n"
        first = inspect("db")["Id"]
        invoke("docker", "create", "--name", "extra", "alpine", "true", fail=True)
        assert invoke("docker", "exec", "trial-db-1", "cat", "/data/value") == "kept\n"
        assert compose("down") == "stop db\nremove db\n"
        assert compose("up", "-d") == "create db\nstart db\n"
        assert inspect("db")["Id"] != first
        invoke("docker", "inspect", first, fail=True)
        print("Verified single-slot admission, execution, reuse and stale ID rejection")
        return None
    if mode == "slots=2":
        port = int(json.loads(config.read_text())["services"]["web"]["ports"][0].split(":")[1])
        assert compose("ps").count("running") == 0
        assert compose("up", "-d") == "create db\nstart db\ncreate web\nstart web\n"
        fetch()
        assert compose("down") == "stop web\nremove web\nstop db\nremove db\n"
        print("Verified volume and image reuse after VM restart")
        return port
    with socket.socket() as busy:
        busy.bind(("127.0.0.1", 0))
        busy.listen()
        port = busy.getsockname()[1]
        serve = ("while :; do { printf 'HTTP/1.0 200 OK\\r\\nContent-Length: 5\\r\\n\\r\\n'; "
                 "cat /data/value; } | nc -l -p 8080 >/dev/null; done")
        web = dict(image="alpine", working_dir="/src", volumes=["./src:/src:ro"],
                   ports=[f"127.0.0.1:{port}:8080"], depends_on=["db"],
                   command=["sh", "-ec", "while :; do nc -l -p 8080 -e nc db 8080 || continue; done"])
        db = dict(image="alpine", volumes=["data:/data"], entrypoint=["sh", "-ec"],
                  environment={"VALUE": "kept"}, command=["printenv VALUE >/data/value; " + serve])
        project = dict(name="trial", services=dict(web=web, db=db), volumes=dict(data={}))
        config.write_text(json.dumps(project))
        expected = "create db\nstart db\ncreate web\nstart web\n"
        assert compose("plan") == "pull db\n" + expected
        assert compose("--dry-run", "up", "-d") == "pull db\n" + expected
        assert not invoke("docker", "ps", "-aq")
        compose("up", "-d", fail=True)
        assert not invoke("docker", "ps", "-aq"), "partial startup leaked containers"
    assert compose("up", "-d") == "pull db\n" + expected
    fetch()
    before = {s: inspect(s) for s in ("web", "db")}
    assert before["web"]["Config"]["Labels"]["com.docker.compose.service"] == "web"
    assert compose("ps").count("running") == 2
    assert compose("up", "-d") == "keep db\nkeep web\n"
    assert all(inspect(s)["Id"] == v["Id"] for s, v in before.items())
    assert compose("-p", "other", "down") == ""
    for value in ("first", "second"):
        (root / "src" / "edit").write_text(value)
        assert invoke("docker", "exec", "trial-web-1", "cat", "/src/edit") == value
    db["image"] = "alpine:wick-compose-missing-test-tag"
    config.write_text(json.dumps(project))
    assert compose("plan").startswith("pull db\nstop db\n")
    compose("up", "-d", fail=True)
    fetch()
    db["image"] = "alpine"
    web["volumes"] = ["./unauthorized:/src:ro"]
    config.write_text(json.dumps(project))
    compose("up", "-d", fail=True)
    assert all(inspect(s)["Id"] == v["Id"] for s, v in before.items())
    web["volumes"] = ["./src:/src:ro"]
    db.update(command=[serve], volumes=["data:/data:ro"])
    config.write_text(json.dumps(project))
    changed = "stop db\nremove db\ncreate db\nstart db\nkeep web\n"
    assert compose("plan") == changed
    assert compose("up", "-d") == changed
    assert inspect("web")["Id"] == before["web"]["Id"]
    assert inspect("db")["Id"] != before["db"]["Id"]
    fetch()
    teardown = "stop web\nremove web\nstop db\nremove db\n"
    assert compose("--dry-run", "down") == teardown
    assert compose("down") == teardown
    assert not compose("down")
    assert invoke("docker", "volume", "ls", "-q") == "trial_data\n"
    assert compose("up", "-d") == expected
    fetch()
    # Leave both services running through signal shutdown.
    print("Verified rollback, plan, up, ps, edits, DNS, HTTP, replacement, volume reuse and down")
    return port


def main(probe, wick, staging, *args):
    if args[0] == "--application":
        from application_test import run
        return run(boot, probe, wick, staging, args[1:])
    scale = args[0] == "--scale"
    mounts_only = args[0] == "--mounts"
    host_pid = args[0] == "--pid-host"
    stock = args[0] == "--docker-compose"
    kernel, seed = args[1:] if scale or mounts_only or host_pid or stock else args
    if not __debug__:
        raise RuntimeError("stack checks require Python assertions")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        root = Path(tmp)
        (root / "src").mkdir()
        (root / "store").mkdir()
        disk = root / "disposable.ext4"
        shutil.copyfile(seed, disk)
        if host_pid or stock:
            phases = ("stock", "stock-resume") if stock else ("denied", "project", "direct")
            for phase in phases:
                with tempfile.TemporaryDirectory(dir=staging) as stage:
                    boot([probe, stage, kernel], root, disk, wick, "slots=3", phase)
            return
        modes = ["slots=3"] if mounts_only else ["pair", "slots=2", "slots=1", "slots=3"]
        if scale:
            modes.extend(f"slots={n}" for n in (12, 4, 8, 16, 32))
        for mode in modes:
            with tempfile.TemporaryDirectory(dir=staging) as stage:
                boot([probe, stage, kernel], root, disk, wick, mode)
        print("Alpine", (root / "store" / "ref-alpine@latest").read_text().strip())


def boot(command, root, disk, wick, mode, phase=None):
    grant = "project-rw" if mode == "slots=3" else "project-ro"
    args = [*command, mode, f"volumes={disk}",
            f"{grant}={root / 'src'}", f"store={root / 'store'}"]
    if phase in ("project", "direct"):
        args.insert(-1, "pid-host=trial" if phase == "project" else "pid-host=*")
    log = root / "vm.log"
    with log.open("w") as output, subprocess.Popen(
        args, stdout=output, stderr=subprocess.STDOUT
    ) as vm:
        try:
            for _ in range(200):
                text = log.read_text(errors="replace")
                if "DOCKER_HOST=" in text:
                    host = text.split("DOCKER_HOST=")[1].splitlines()[0].strip()
                    break
                if vm.poll() is not None:
                    raise RuntimeError("VM failed to start")
                time.sleep(0.05)
            else:
                raise RuntimeError("VM startup timeout")
            port = exercise(str(Path(wick).resolve()), root, host, mode, Path(command[1]), phase)
            vm.terminate()
            if vm.wait(timeout=15) or "VM resources released" not in log.read_text():
                raise RuntimeError("shutdown failed")
            assert not list(Path(command[1]).glob("wick-base*")), "archive leaked at shutdown"
            if port is None:
                return
            with socket.socket() as listener:
                listener.settimeout(1)
                if listener.connect_ex(("127.0.0.1", port)) == 0:
                    raise RuntimeError("listener survived shutdown")
        except BaseException:
            vm.kill()
            vm.wait()
            print(log.read_text(errors="replace")[-2400:], file=sys.stderr)
            raise


if __name__ == "__main__":
    main(*sys.argv[1:])
