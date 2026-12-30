"""Check completion barriers and shutdown against a disposable Wick pool."""
import argparse
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time


def exercise(args, directory):
    project = "life" + secrets.token_hex(4)
    file = directory / "compose.yaml"
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("COMPOSE_", "DOCKER_CONTEXT"))}
    env["DOCKER_HOST"] = "unix://" + args.socket
    compose = [args.wick, "compose", "-p", project, "-f", str(file)]

    def call(*command, fail=False):
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=45)
        if bool(result.returncode) != fail:
            raise AssertionError((command, result.returncode, result.stdout, result.stderr))
        return result.stderr if fail else result.stdout

    def inspect(service):
        return json.loads(call("docker", "inspect", f"{project}-{service}-1"))[0]

    def ready(count):
        for _ in range(50):
            if call("docker", "logs", f"{project}-app-1").splitlines().count("ready") == count:
                return
            time.sleep(.05)
        raise AssertionError("app never became ready")

    definition = """services:
  job:
    image: alpine
    network_mode: none
    command: [sh, -ec, "sleep 0.3; exit 0"]
  app:
    image: alpine
    network_mode: none
    depends_on: {job: {condition: service_completed_successfully}}
    stop_grace_period: 2s
    command: [sh, -ec, "trap 'exit 23' TERM; echo ready; while :; do sleep 0.05; done"]
  web:
    image: alpine
    network_mode: none
    command: sleep 300
    depends_on: {job: {condition: service_completed_successfully}, app: {condition: service_started}}
"""
    file.write_text(definition)
    try:
        plan = call(*compose, "plan").splitlines()
        assert plan.count("wait job") == 1 and plan.index("start job") < plan.index("wait job") < plan.index("create app"), plan
        call(*compose, "up", "-d")
        assert inspect("job")["State"]["Status"] == "exited"
        ready(1)
        identity = inspect("app")["Id"]
        job_before = inspect("job")
        web_before = inspect("web")
        assert call(*compose, "stop", "--dry-run") == "stop web\nstop app\n"
        call(*compose, "stop", "web", "unknown", fail=True)
        assert inspect("web")["State"]["Running"]
        assert call(*compose, "restart", "--timeout=2", "app") == "restart app\n"
        ready(2)
        assert call(*compose, "restart", "app", "--no-deps", "-t", "0") == "restart app\n"
        ready(3)
        assert inspect("app")["Id"] == identity
        for service, before in (("job", job_before), ("web", web_before)):
            after = inspect(service)
            assert after["Id"] == before["Id"]
            assert after["State"] == before["State"]
        assert call(*compose, "restart", "--no-deps", "--dry-run", "web", "app") == (
            "restart app\nrestart web\n")
        assert call(*compose, "restart", "--no-deps=true", "--dry-run") == (
            "start job\nrestart app\nrestart web\n")
        assert call(*compose, "restart", "--no-deps=false", "--dry-run", "app") == "restart app\n"
        call(*compose, "restart", "--no-deps", "app", "unknown", fail=True)
        ready(3)
        call(*compose, "stop", "app")
        assert inspect("app")["State"]["ExitCode"] == 23
        assert call(*compose, "stop", "-t", "0") == "stop web\n"
        assert inspect("web")["State"]["ExitCode"] == 137
        assert call(*compose, "stop") == ""
        call(*compose, "down")
        file.write_text(definition.replace("exit 0", "exit 7"))
        assert "job exited with status 7" in call(*compose, "up", "-d", fail=True)
        assert len(call(*compose, "ps").splitlines()) == 1

        # Reuse a running prerequisite. Only this invocation's job may be removed.
        base = "services:\n  base: {image: alpine, network_mode: none, command: sleep 300}\n"
        file.write_text(base)
        call(*compose, "up", "-d")
        original = inspect("base")["Id"]
        file.write_text(base + definition.split("\n", 1)[1].replace("exit 0", "exit 7")
                        .replace("  job:\n", "  job:\n    depends_on: [base]\n"))
        assert "job exited with status 7" in call(*compose, "up", "-d", fail=True)
        assert inspect("base")["Id"] == original and inspect("base")["State"]["Running"]
        assert len(call(*compose, "ps").splitlines()) == 2
    finally:
        call(*compose, "down", "-t", "0")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
    print("Compose lifecycle checks passed")
