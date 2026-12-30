"""Verify Compose ps dry-run and no-trunc against a disposable engine socket."""
import json
import select
import socket
import subprocess
import sys
import tempfile
from pathlib import Path


def list_containers(wick, root, listener, snapshot, args):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    with subprocess.Popen([wick, "compose", "-p", "demo", "-f", root / "compose.yaml", *args], cwd=root,
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            with listener.accept()[0] as conn:
                conn.settimeout(5)
                request = b""
                while b"\r\n\r\n" not in request:
                    packet = conn.recv(4096)
                    assert packet and len(request) < 8192
                    request += packet
                assert request.split(b"\r\n", 1)[0] == b"GET /v1.52/wick/compose/v1 HTTP/1.1", request
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + snapshot)
            stdout, stderr = proc.communicate(timeout=5)
            assert proc.returncode == 0 and not stderr, (args, stdout, stderr)
            assert not select.select([listener], [], [], 0)[0], args
            return stdout
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def exercise(wick, root, listener):
    containers = []
    for service, state, identity in (("app", "running", "a"), ("db", "exited", "b")):
        containers.append(dict(id=identity * 64, name=f"demo-{service}-1", state=state,
                               owner=dict(project="demo", service=service, number=1, hash="c" * 64),
                               digest=None, private=False, published=False, bound=False))
    snapshot = json.dumps(dict(capacity=32, containers=containers, images=[], volumes=False,
                               publish=False, export_path=None, writable=False)).encode()
    cases = [([], b"demo-app-1"), (["-aq"], b"b" * 64),
             (["app", "--format=json"], b'"Service":"app"'),
             (["--filter=status=exited", "--services"], b"db\n")]
    for flags, marker in cases:
        expected = list_containers(wick, root, listener, snapshot, ["ps", *flags])
        assert marker in expected, expected
        for args in (["--dry-run", "ps", *flags], ["ps", "--dry-run", *flags],
                     ["ps", *flags, "--dry-run=true"], ["ps", *flags, "--dry-run=false"],
                     ["--dry-run=false", "ps", *flags]):
            assert list_containers(wick, root, listener, snapshot, args) == expected, args

    # Compose v5.8.1 cmd/compose/ps.go and cmd/formatter/container.go:
    # quiet IDs are always full; formatted JSON IDs honor the final boolean.
    for flags, full in (
        ([], False),
        (["--no-trunc"], True),
        (["--no-trunc=true"], True),
        (["--no-trunc=false"], False),
        (["--no-trunc", "--no-trunc=false"], False),
        (["--no-trunc=false", "--no-trunc"], True),
    ):
        def ps(*args):
            return list_containers(wick, root, listener, snapshot, ["ps", *flags, *args])

        rows = [json.loads(line) for line in ps("-a", "--format=json").splitlines()]
        assert {row["ID"] for row in rows} == {key * (64 if full else 12) for key in "ab"}
        assert set(ps("-aq").splitlines()) == {b"a" * 64, b"b" * 64}
        assert ps("--quiet") == b"a" * 64 + b"\n"
        assert ps("--quiet=true") == ps("-q")
        assert ps("-q", "--quiet=false") == ps()
        assert ps("--services", "--filter=status=exited") == b"db\n"
        row = json.loads(ps("db", "--filter=status=exited", "--format=json"))
        assert row["ID"] == "b" * (64 if full else 12)
        assert ps() == b"NAME\tSERVICE\tSTATE\tPORTS\ndemo-app-1\tapp\trunning\t\n"
        assert ps("app", "--filter=status=exited", "--format=json") == b""

    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    for args in (["ps", "--no-trunc=invalid"], ["ps", "--dry-run=invalid"],
                 ["ps", "--dry-run", "--filter=name=app"]):
        result = subprocess.run([wick, "compose", *args], cwd=root, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode == 1 and not result.stdout, result
        assert not select.select([listener], [], [], 0)[0], args


def exercise_orphans(wick, root, listener):
    # Compose v5.8.1 cmd/compose/ps.go runPs uses the selected project services
    # only when requested by name or when --orphans=false.
    containers = []
    for identity, project, service, state, owner_key in (
        ("a", "demo", "app", "running", "owner"),
        ("b", "demo", "removed", "running", "owner"),
        ("c", "demo", "finished", "exited", "owner"),
        ("d", "demo", "debug", "running", "owner"),
        ("e", "other", "app", "running", "owner"),
        ("f", "demo", "external", "running", "external"),
    ):
        record = dict(id=identity * 64, name=f"{project}-{service}-1", state=state,
                      owner=None, digest=None, private=False, published=False, bound=False)
        record[owner_key] = dict(project=project, service=service, number=1, hash="c" * 64)
        containers.append(record)
    snapshot = json.dumps(dict(capacity=32, containers=containers, images=[], volumes=False,
                               publish=False, export_path=None, writable=False)).encode()
    (root / "compose.yaml").write_text("""services:
  app: {image: alpine}
  debug: {image: alpine, profiles: [debug]}
""")

    def ps(*args, profile=False):
        flags = ["--profile", "debug"] if profile else []
        return list_containers(wick, root, listener, snapshot, [*flags, "ps", *args])

    for flags, expected in (
        ([], "abdf"),
        (["--orphans"], "abdf"),
        (["--orphans=true"], "abdf"),
        (["--orphans=false"], "a"),
        (["--orphans", "--orphans=false"], "a"),
        (["--orphans=false", "--orphans"], "abdf"),
    ):
        assert set(ps(*flags, "-q").splitlines()) == {key.encode() * 64 for key in expected}
        assert ps(*flags, "-q", "app") == b"a" * 64 + b"\n"
    assert set(ps("-aq").splitlines()) == {key.encode() * 64 for key in "abcdf"}
    assert ps("-aq", "--orphans=false") == b"a" * 64 + b"\n"
    assert ps("--filter=status=exited", "--services") == b"finished\n"
    assert not ps("--filter=status=exited", "--orphans=false", "-q")
    assert set(ps("--orphans=false", "--services", profile=True).splitlines()) == {b"app", b"debug"}
    assert ps("--orphans=false", "--services", "debug") == b"debug\n"
    assert b"demo-removed-1" in ps("--orphans")
    assert b"demo-removed-1" not in ps("--orphans=false")
    rows = [json.loads(line) for line in ps("--format=json", "--dry-run").splitlines()]
    assert {row["Service"] for row in rows} == {"app", "removed", "debug", "external"}
    rows = [json.loads(line) for line in ps("--format=json", "--orphans=false").splitlines()]
    assert [row["Service"] for row in rows] == ["app"]

    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    result = subprocess.run([wick, "compose", "ps", "--orphans=invalid"], cwd=root,
                            env=env, capture_output=True, timeout=5)
    assert result.returncode == 1 and not result.stdout, result
    assert not select.select([listener], [], [], 0)[0]


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        root = Path(directory)
        (root / "compose.yaml").write_text("services: {app: {image: alpine}, db: {image: alpine}}\n")
        listener.bind(str(root / "sock"))
        listener.settimeout(5)
        listener.listen()
        wick = Path(sys.argv[1]).resolve()
        exercise(wick, root, listener)
        exercise_orphans(wick, root, listener)
    print("Compose ps dry-run, no-trunc and orphan filtering match inspection without mutations")
