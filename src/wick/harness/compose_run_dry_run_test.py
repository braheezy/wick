"""Verify one-off previews against a disposable snapshot-only engine socket."""
import json
import select
import socket
import subprocess
import sys
import tempfile
from pathlib import Path


def preview(wick, root, listener, args, images, cached=False, containers=(),
            extra_env=None, warning=False):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    env.update(extra_env or {})
    with subprocess.Popen([wick, "compose", "-p", "demo", *args], cwd=root,
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            with listener.accept()[0] as conn:
                conn.settimeout(5)
                request = b""
                while b"\r\n\r\n" not in request:
                    packet = conn.recv(4096)
                    assert packet and len(request) < 8192
                    request += packet
                line = request.split(b"\r\n", 1)[0]
                prefix = b"GET /v1.52/wick/compose/v1?images="
                if line == b"GET /v1.52/wick/compose/v1 HTTP/1.1":
                    names = []
                else:
                    assert line.startswith(prefix) and line.endswith(b" HTTP/1.1"), line
                    names = line[len(prefix):-len(b" HTTP/1.1")].decode().split(",")
                assert sorted(names) == sorted(images), (args, names)
                digest = "sha256:" + "a" * 64 if cached else None
                snapshot = dict(capacity=32, containers=containers, volumes=True, publish=True,
                                export_path=None, writable=False,
                                images=[dict(name=name, digest=digest) for name in names])
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" +
                             json.dumps(snapshot).encode())
            stdout, stderr = proc.communicate(timeout=5)
            assert proc.returncode == 0, (args, stdout, stderr)
            assert (b"Found orphan container" in stderr) == warning, (args, stderr)
            if not warning:
                assert not stderr, (args, stderr)
            assert not select.select([listener], [], [], 0)[0], args
            return stdout.decode().splitlines()
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def exercise(wick, root, listener):
    expected = ["create db", "start db", "create app", "start app"]
    for args in (["run", "--dry-run"], ["--dry-run", "run"],
                 ["run", "--dry-run=true", "--rm"], ["run", "--dry-run", "-d"],
                 ["--dry-run=false", "run", "--dry-run"],
                 ["run", "--dry-run", "--interactive=false"],
                 ["run", "--dry-run", "--quiet"]):
        assert preview(wick, root, listener, [*args, "app", "echo", "--dry-run=false"],
                       ["alpine", "busybox"], cached=True) == expected
    assert preview(wick, root, listener, ["run", "--dry-run", "--no-deps", "app"],
                   ["alpine"]) == ["pull app", "create app", "start app"]
    assert preview(wick, root, listener, ["run", "--dry-run", "--no-deps", "--pull=always", "app"],
                   ["alpine"], cached=True) == ["pull alpine", "replan after pull"]
    assert preview(wick, root, listener, ["run", "--dry-run", "--build", "builder"],
                   ["demo-builder"]) == ["build builder", "replan after build"]

    running = [dict(id=identity * 64, name=f"demo-{service}-1", state="running",
                    owner=dict(project="demo", service=service, number=1, hash="c" * 64),
                    digest="sha256:" + "a" * 64, private=False, published=False, bound=False)
               for service, identity in (("app", "a"), ("db", "b"))]
    assert preview(wick, root, listener,
                   ["run", "--dry-run", "--no-recreate", "-e", "TOKEN=fixture-secret", "app"],
                   ["alpine", "busybox"], cached=True,
                   containers=running) == ["keep db", "create app", "start app"]

    exercise_orphans(wick, root, listener)
    exercise_patterns(wick, root, listener)
    exercise_profiles(wick, root, listener)

    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    for args in (["run", "--dry-run=invalid", "app"], ["run", "--dry-run"],
                 ["run", "--rm=invalid", "app"], ["run", "--dry-run", "unknown"]):
        result = subprocess.run([wick, "compose", *args], cwd=root, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode == 1 and not result.stdout, (args, result)
        assert not select.select([listener], [], [], 0)[0], args


def exercise_profiles(wick, root, listener):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    file = root / "profiles.yaml"
    prefix = ["-f", file.name]
    file.write_text("""services:
  web: {image: alpine, profiles: [dev, data], depends_on: [db]}
  db: {image: busybox, profiles: [data]}
  tool: {image: busybox}
""")
    # An exact inactive target enables both profiles. Removing startup
    # dependencies must not add the db image to the Engine request.
    for command in (["up", "--dry-run", "-d"], ["run", "--dry-run"]):
        assert preview(wick, root, listener, [*prefix, *command, "web"], ["alpine", "busybox"],
                       cached=True) == ["create db", "start db", "create web", "start web"]
        assert preview(wick, root, listener, [*prefix, *command, "--no-deps", "web"], ["alpine"],
                       cached=True) == ["create web", "start web"]

    def reject(*args):
        result = subprocess.run([wick, "compose", "-p", "demo", *prefix, *args],
                                cwd=root, env=env, capture_output=True, timeout=4)
        assert result.returncode == 1 and not result.stdout, result
        assert not select.select([listener], [], [], 0)[0], result

    # The dev profile already enables web. Naming web cannot implicitly
    # enable data and selecting tool cannot hide web's broken dependency.
    commands = (["up", "--dry-run", "--no-deps", "web"], ["create", "--dry-run", "web"],
                ["run", "--dry-run", "--no-deps", "web"], ["build", "--print", "web"],
                ["pull", "--dry-run", "web"], ["plan", "--offline", "web"])
    for args in (*commands, ["start", "web"], ["restart", "web"], ["up", "--dry-run", "tool"]):
        reject("--profile", "dev", *args)
    file.write_text(file.read_text().replace("[dev, data]", "[dev]"))
    for args in commands:
        reject(*args)
    file.write_text(file.read_text().replace("depends_on: [db]",
                    "depends_on: {db: {condition: service_started, required: false}}"))
    assert preview(wick, root, listener, [*prefix, "run", "--dry-run", "web"], ["alpine"],
                   cached=True) == ["create web", "start web"]


def exercise_patterns(wick, root, listener):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")

    def offline(*args):
        return subprocess.check_output([wick, "compose", "-p", "demo", *args], cwd=root, env=env, timeout=5)

    built = json.loads(offline("build", "--print", "b*"))
    assert list(built["target"]) == ["builder"], built
    assert offline("pull", "--dry-run", "d?") == b"Would pull busybox\n"
    (root / "publish.yaml").write_text("""services:
  app: {image: example/app:test, build: .}
  app-dev: {image: example/dev:test, build: ., profiles: [dev]}
  utility: {image: example/utility:test, build: .}
""")
    assert offline("-f", "publish.yaml", "push", "--dry-run", "app*") == b"Would push example/app:test\n"
    assert offline("plan", "--offline", "d?").splitlines() == [b"pull db", b"create db", b"start db"]
    graph = offline("alpha", "viz", "a[p]p")
    assert b'"app"' in graph and b'"db"' in graph and b'"builder"' not in graph
    assert preview(wick, root, listener, ["create", "--dry-run", "d*"], ["busybox"], cached=True) == ["create db"]
    assert preview(wick, root, listener, ["up", "--dry-run", "-d", "--scale=app=1", "a*", "app"],
                   ["alpine", "busybox"], cached=True) == ["create db", "start db", "create app", "start app"]
    for args in (["run", "--dry-run", "a*"], ["create", "--dry-run", "db", "bad*"]):
        result = subprocess.run([wick, "compose", *args], cwd=root, env=env, capture_output=True, timeout=5)
        assert result.returncode and not select.select([listener], [], [], 0)[0], result


def exercise_orphans(wick, root, listener):
    def container(service, identity, state="running", project="demo", one_off=None):
        owner = dict(project=project, service=service, number=1, hash="c" * 64)
        if one_off:
            owner["one_off_service"] = one_off
        return dict(id=identity * 64, name=f"{project}-{service}-1", state=state,
                    owner=owner, digest="sha256:" + "a" * 64, private=False,
                    published=False, bound=False)

    containers = [
        container("removed", "a"), container("finished", "b", "exited"),
        container("db", "c"), container("builder", "d"),
        container("removed", "e", project="other"),
        container("run-live", "f", one_off="app"),
        container("run-done", "1", "exited", one_off="app"),
        container("run-other", "2", one_off="builder"),
        container("run-0123456789abcdef", "3"),
        container("debug", "4"),
    ]
    cleanup = ["stop removed", "remove removed", "remove finished", "remove run-done"]

    def check(args, expected, images=("alpine",), **kwargs):
        result = preview(wick, root, listener, args, images, cached=True,
                         containers=containers, **kwargs)
        assert result == expected, (args, result, expected)

    run = ["run", "--dry-run", "--no-deps", "--rm"]
    launch = ["create app", "start app"]
    check([*run, "--remove-orphans", "app"], cleanup + launch)
    check([*run, "--remove-orphans=false", "app"], launch, warning=True)
    check([*run, "app", "--remove-orphans"], launch, warning=True)
    check([*run, "app"], cleanup + launch, extra_env={"COMPOSE_REMOVE_ORPHANS": "true"})
    check([*run, "app"], launch, extra_env={"COMPOSE_IGNORE_ORPHANS": "true"})
    (root / ".env").write_text("COMPOSE_REMOVE_ORPHANS=true\n")
    try:
        check([*run, "app"], cleanup + launch)
        check([*run, "--remove-orphans=false", "app"], launch, warning=True)
    finally:
        (root / ".env").unlink()
    up = ["up", "--dry-run", "-d", "--no-deps", "--scale", "app=1"]
    check([*up, "--remove-orphans", "app"], cleanup + launch)
    check([*up, "--remove-orphans=false", "app"], launch, warning=True)
    check(["run", "--dry-run", "--rm", "--no-recreate", "--remove-orphans", "app"],
          cleanup + ["keep db", *launch], images=("alpine", "busybox"))
    for flag, expected in (("--remove-orphans", cleanup), ("--remove-orphans=false", [])):
        lines = preview(wick, root, listener,
                        ["plan", "--format=json", "--no-deps", "--scale", "app=1", flag, "app"],
                        ("alpine",), cached=True, containers=containers)
        steps = json.loads("\n".join(lines))["steps"]
        assert [f"{step['action']} {step['service']}" for step in steps] == expected + launch

    down = ["down", "--dry-run"]
    teardown = ["stop run-live", "remove run-live", "remove run-done", *cleanup[:-1],
                "stop run-0123456789abcdef", "remove run-0123456789abcdef"]
    check([*down, "--remove-orphans", "app"], teardown, images=())
    check([*down, "--remove-orphans=false", "app"], [], images=())
    check([*down, "app"], teardown, images=(),
          extra_env={"COMPOSE_REMOVE_ORPHANS": "1", "COMPOSE_IGNORE_ORPHANS": "true"})

    for args in ([*run, "--remove-orphans", "app"],
                 [*up, "--remove-orphans", "app"],
                 [*run, "--remove-orphans=invalid", "app"],
                 [*up, "--remove-orphans=invalid", "app"],
                 [*down, "--remove-orphans=invalid", "app"]):
        env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock",
                   COMPOSE_IGNORE_ORPHANS="true")
        result = subprocess.run([wick, "compose", "-p", "demo", *args],
                                cwd=root, env=env, capture_output=True, timeout=5)
        assert result.returncode != 0 and not result.stdout, (args, result)
        assert not select.select([listener], [], [], 0)[0], args


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        root = Path(directory)
        (root / "compose.yaml").write_text("""services:
  app: {image: alpine, depends_on: [db], scale: 3}
  db: {image: busybox}
  builder: {build: .}
  debug: {image: alpine, profiles: [debug]}
""")
        (root / "Dockerfile").write_text("FROM alpine\n")
        listener.bind(str(root / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), root, listener)
    print("Compose run previews one-off startup and image preparation without mutations")
