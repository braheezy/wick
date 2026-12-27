"""Run health, recovery and dependency checks on a disposable Wick pool."""
import argparse
import io
import json
import tarfile
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time


def exercise(args, directory):
    project = "health" + secrets.token_hex(4)
    db = project + "-db-1"
    file = directory / "compose.yaml"
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("COMPOSE_", "DOCKER_CONTEXT"))}
    env["DOCKER_HOST"] = "unix://" + args.socket
    compose = [args.wick, "compose", "-p", project, "-f", str(file)]

    def call(*command, fail=False):
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=30)
        if bool(result.returncode) != fail:
            raise AssertionError((command, result.returncode, result.stdout, result.stderr))
        return result.stderr if fail else result.stdout

    def state(name=db):
        return json.loads(call("docker", "inspect", name))[0]["State"]

    def wait(status, name=db):
        for _ in range(50):
            data = state(name)
            if data["Health"]["Status"] == status:
                return data["Health"]["FailingStreak"]
            time.sleep(.05)
        raise AssertionError((status, data))

    definition = """services:
  db:
    image: alpine
    network_mode: none
    command: [sh, -ec, "sleep 0.5; touch /tmp/ready; exec sleep 300"]
    healthcheck:
      test: [CMD, /usr/bin/test, -f, /tmp/ready]
      interval: 100ms
      timeout: 500ms
      start_period: 2s
      start_interval: 50ms
      retries: 2
  app:
    image: alpine
    network_mode: none
    command: sleep 300
    depends_on: {db: {condition: service_healthy}}
"""
    file.write_text(definition)
    events = subprocess.Popen(["docker", "events", "-f", "event=health_status", "-f",
                               "container=" + db, "--format", "{{.Action}}"],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        plan = call(*compose, "plan").splitlines()
        assert plan.index("start db") < plan.index("healthy db") < plan.index("create app")
        call(*compose, "up", "-d")
        assert state()["Health"]["Status"] == "healthy"
        assert state(project + "-app-1")["Running"]
        call("docker", "exec", db, "rm", "/tmp/ready")
        assert wait("unhealthy") >= 2
        failure = call(*compose, "up", "-d", fail=True)
        assert "dependency not healthy" in failure, failure
        retained = subprocess.run([*compose, "up", "--wait", "--progress=json", "db"],
                                  env=env, capture_output=True, text=True, timeout=30)
        assert retained.returncode and "dependency not healthy" in retained.stderr, retained
        ready = [json.loads(line) for line in retained.stdout.splitlines()]
        failed, = [r for r in ready if r["action"] == "ready" and r["phase"] == "failed"]
        assert failed["retained"] and failed["probe"]["exit_code"] == 1, failed
        assert failed["probe"]["failures"] >= 2
        assert state()["Running"]
        call("docker", "exec", db, "touch", "/tmp/ready")
        assert wait("healthy") == 0
        call(*compose, "restart", "-t", "0", "db")
        assert wait("healthy") == 0
        call(*compose, "down", "-t", "0")
        assert events.poll() is None, events.communicate()
        events.terminate()
        output, errors = events.communicate(timeout=5)
        assert output.splitlines()[:3] == [
            "health_status: healthy", "health_status: unhealthy", "health_status: healthy"
        ], (output, errors)
        for test, expected in (
                ('"echo private-probe-output >&2; exit 7"', dict(exit_code=7)),
                ('"exit 124"', dict(exit_code=124)),
                ('"sleep 30"', dict(timeout_ms=500)),
                ('[NONE]', dict(reason="disabled"))):
            file.write_text(definition.replace("[CMD, /usr/bin/test, -f, /tmp/ready]", test)
                            .replace("start_period: 2s", "start_period: 0s"))
            result = subprocess.run([*compose, "up", "-d", "-t", "0", "--progress=json"],
                                    env=env, capture_output=True, text=True, timeout=30)
            assert result.returncode and "dependency not healthy" in result.stderr, result
            assert "private-probe-output" not in result.stdout + result.stderr
            rows = [json.loads(line) for line in result.stdout.splitlines()]
            checks = [r for r in rows if r["action"] == "healthy" and r.get("probe")]
            assert checks and checks[-1]["phase"] == "failed", rows
            sample = checks[-1]["probe"]
            assert expected.items() <= sample.items(), sample
            if test != "[NONE]":
                assert sample["retries"] == 2 and sample["failures"] == 2
                assert checks[0]["phase"] == "progress" and checks[0]["probe"]["failures"] == 1
            assert any(r["phase"] == "failed" and r["dependency"] == "db" for r in rows)
            assert checks[-1]["retained"]
            assert len(call(*compose, "ps").splitlines()) == 1
            assert state()["Status"] == "exited"
            call(*compose, "down", "-t", "0")
        file.write_text(definition.replace("sleep 0.5; touch /tmp/ready; exec sleep 300",
                                           "echo startup-failed; exit 17")
                        .replace("    healthcheck:", "    restart: always\n    healthcheck:")
                        .replace("interval: 100ms", "interval: 10s"))
        error = call(*compose, "up", "-d", "--progress=plain", fail=True)
        assert "last exit 17" in error and "wick compose logs db" in error, error
        assert state()["Status"] == "exited"
        assert "startup-failed" in call(*compose, "logs", "db")
    finally:
        if events.poll() is None:
            events.terminate()
            events.communicate(timeout=5)
        call(*compose, "down", "-t", "0")

    # A local image with an inherited shell check. Preserve the original
    # layer bytes so the image needs no additional registry access.
    tag = project + ":probe"
    saved = subprocess.check_output(["docker", "save", "alpine"], env=env, timeout=30)
    archive = io.BytesIO()
    with tarfile.open(fileobj=io.BytesIO(saved)) as src, tarfile.open(
            fileobj=archive, mode="w", format=tarfile.USTAR_FORMAT) as dst:
        record, = json.load(src.extractfile("manifest.json"))
        cfg = json.load(src.extractfile(record["Config"]))
        cfg["config"]["Healthcheck"] = {"Test": ["CMD-SHELL", "exit 0"], "Interval": 100000000}
        record.update(Config="config.json", RepoTags=[tag])
        for key, data in [("manifest.json", json.dumps([record]).encode()),
                          ("config.json", json.dumps(cfg).encode())]:
            entry = tarfile.TarInfo(key)
            entry.size = len(data)
            dst.addfile(entry, io.BytesIO(data))
        for layer in record["Layers"]:
            dst.addfile(src.getmember(layer), src.extractfile(layer))
    subprocess.run(["docker", "load"], env=env, input=archive.getvalue(), timeout=30, check=True)
    try:
        for flags in ([], ["--no-healthcheck"]):
            call("docker", "run", "-d", "--name", db, "--network", "none", *flags,
                 tag, "sleep", "300")
            if flags:
                assert not state().get("Health")
            else:
                assert wait("healthy") == 0
            call("docker", "rm", "-f", db)
    finally:
        call("docker", "rmi", tag)

    try:
        call("docker", "run", "-d", "--name", db, "--network", "none",
             "--health-cmd", "touch /tmp/probing; sleep 30", "--health-interval", "100ms",
             "--health-timeout", "10s", "alpine", "sleep", "300")
        for _ in range(30):
            if "probing" in call("docker", "exec", db, "ls", "/tmp"):
                break
            time.sleep(.05)
        else:
            raise AssertionError(state())
        start = time.monotonic()
        call("docker", "stop", "-t", "0", db)
        assert time.monotonic() - start < 5
    finally:
        call("docker", "rm", "-f", db)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
    print("Compose health checks passed")
