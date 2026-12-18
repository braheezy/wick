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


def exercise(wick, root, host, mode, stage):
    env = dict(PATH=os.environ["PATH"], HOME=str(root), DOCKER_HOST=host,
               DOCKER_CONFIG=str(root / "config"))

    def invoke(*args, fail=False):
        p = subprocess.run(args, cwd=root, env=env, text=True, capture_output=True, timeout=60)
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
        raise RuntimeError("private backend did not respond")

    config = root / "compose.yaml"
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
                   command=["sh", "-ec", "while :; do nc -l -p 8080 -e nc db 8080; done"])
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
    assert compose("up", "-d") == expected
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
    scale = args[0] == "--scale"
    kernel, seed = args[1:] if scale else args
    if not __debug__:
        raise RuntimeError("stack checks require Python assertions")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        root = Path(tmp)
        (root / "src").mkdir()
        (root / "store").mkdir()
        disk = root / "disposable.ext4"
        shutil.copyfile(seed, disk)
        modes = ["pair", "slots=2", "slots=1"]
        if scale:
            modes.extend(f"slots={n}" for n in (12, 4, 8, 16, 32))
        for mode in modes:
            with tempfile.TemporaryDirectory(dir=staging) as stage:
                boot([probe, stage, kernel], root, disk, wick, mode)
        print("Alpine", (root / "store" / "ref-alpine@latest").read_text().strip())


def boot(command, root, disk, wick, mode):
    args = [*command, mode, f"volumes={disk}",
            f"project-ro={root / 'src'}", f"store={root / 'store'}"]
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
            port = exercise(str(Path(wick).resolve()), root, host, mode, Path(command[1]))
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
