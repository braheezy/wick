"""Verify Compose ps dry-run and no-trunc against a disposable engine socket."""
import json
import select
import socket
import subprocess
import sys
import tempfile
from pathlib import Path


def list_containers(wick, root, listener, snapshot, args, details=None):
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
            if details is not None:
                with listener.accept()[0] as conn:
                    conn.settimeout(5)
                    request = conn.makefile("rb").readline()
                    size = b"&size=true" if any(".Size" in arg for arg in args) else b""
                    assert request == b"GET /v1.52/containers/json?all=1" + size + b" HTTP/1.1\r\n", request
                    conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + json.dumps(details).encode())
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
        assert ps("-a", "--all=false", "-q") == b"a" * 64 + b"\n"
        assert ps("--services", "--services=false") == ps()
        assert ps("--services", "--format=json") == b"app\n"
        assert ps("--quiet") == b"a" * 64 + b"\n"
        assert ps("--quiet=true") == ps("-q")
        assert ps("-q", "--quiet=false") == ps()
        assert ps("--services", "--filter=status=exited") == b"db\n"
        row = json.loads(ps("db", "--filter=status=exited", "--format=json"))
        assert row["ID"] == "b" * (64 if full else 12)
        assert ps() == b"NAME\tIMAGE\tCOMMAND\tSERVICE\tCREATED\tSTATUS\tPORTS\ndemo-app-1\t\t\tapp\t\trunning\t\n"
        assert ps("app", "--filter=status=exited", "--format=json") == b""

    containers[0].update(image="alpine", bindings=[dict(host=8080, guest=80)], published=True)
    state = json.loads(snapshot)
    state.update(container_list=True, containers=containers[::-1])
    command = "python -m http.server 80"
    details = [dict(Id="a"*64, Command=command, Created=1700000000, State="running",
                    Status="Up (healthy)", Labels={"demo": "test"}, Mounts=[{"Name": "data"}],
                    NetworkSettings={"Networks": {"default": {}}}),
               dict(Id="b"*64, Command="false", Created=1700000001, State="exited", Status="Exited (7)")]
    def rich(*flags):
        return list_containers(wick, root, listener, json.dumps(state).encode(), ["ps", "-a", *flags], details)

    app, db = map(json.loads, rich("--format=json").splitlines())
    assert app["Image"] == "alpine" and app["Command"] == json.dumps(command[:19] + "…", ensure_ascii=False)
    assert app["CreatedAt"] and app["RunningFor"].endswith(" ago")
    assert app["Health"] == "healthy" and app["Labels"] == "demo=test"
    assert app["Networks"] == "default" and app["Mounts"] == "data" and app["LocalVolumes"] == "1"
    assert app["Publishers"] == [dict(URL="127.0.0.1", TargetPort=80, PublishedPort=8080, Protocol="tcp")]
    assert db["ExitCode"] == 7 and db["Publishers"] is None
    assert command.encode() in rich("--format=table", "--no-trunc")
    assert b"127.0.0.1:8080->80/tcp" in rich()
    assert rich(r"--format=table {{.Service}}\t{{.State}}") == b"SERVICE\tSTATE\napp\trunning\ndb\texited\n"
    assert rich("--format={{.Name}} {{.ExitCode}}") == b"demo-app-1 0\ndemo-db-1 7\n"
    assert rich('--format={{range .Publishers}}{{$.Service}} {{.PublishedPort}}/{{.Protocol}}{{else}}none{{end}}') == b"app 8080/tcp\nnone\n"
    assert rich('--format={{if eq .State "running"}}{{with .Health}}{{.}}{{end}}{{else}}{{.ExitCode}}{{end}}') == b"healthy\n7\n"
    assert rich('--format={{if .Publishers}}{{(index .Publishers 0).URL}}{{end}}') == b"127.0.0.1\n\n"
    details[0].update(SizeRw=1500, SizeRootFs=2500000)
    assert rich("--format={{.Size}}") == b"1.5kB (virtual 2.5MB)\n0B\n"
    details[0]["Labels"]["example.team_name"] = "a,b=c"
    assert rich(r'--format=table {{upper .Service}}\t{{.Label "example.team_name"}}') == (
        b"SERVICE\tteam name\nAPP\ta,b=c\nDB\t\n")
    assert rich('--format={{join (split .Name "-") "/" | upper}}') == b"DEMO/APP/1\nDEMO/DB/1\n"
    assert rich("--format={{pad (truncate .Name 4) 1 2}}") == b" demo  \n demo  \n"
    assert json.loads(rich("--format={{json .Publishers}}").splitlines()[0]) == app["Publishers"]
    details[0]["Ports"] = [
        dict(PrivatePort=80, Type="tcp", PublicPort=8080, IP="127.0.0.1"),
        dict(PrivatePort=82, Type="tcp"), dict(PrivatePort=81, Type="tcp"),
        dict(PrivatePort=82, Type="udp"),
    ]
    enriched = json.loads(rich("--format=json").splitlines()[0])
    assert enriched["Ports"] == "81-82/tcp, 82/udp, 127.0.0.1:8080->80/tcp", enriched
    assert enriched["Publishers"][1] == dict(URL="", TargetPort=81, PublishedPort=0, Protocol="tcp")
    details[0]["Id"] = "f" * 64
    assert json.loads(rich("--format=json"))["Service"] == "db"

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
