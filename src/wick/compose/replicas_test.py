"""Exercise replica identity, health barriers and DNS on a five-slot Wick pool."""
import argparse
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile
import time


def exercise(args, root):
    project = "scale" + secrets.token_hex(4)
    file = root / "compose.yaml"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("COMPOSE_", "DOCKER_CONTEXT"))}
    env["DOCKER_HOST"] = "unix://" + args.socket
    client = [args.wick, "compose", "-p", project, "-f", str(file)]
    reader = project + "-reader-1"

    def call(*command, fail=False):
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=45)
        if bool(result.returncode) != fail:
            raise AssertionError((command, result.returncode, result.stdout, result.stderr))
        return result.stderr if fail else result.stdout

    def compose(*command, **kwargs):
        return call(*client, *command, **kwargs)

    def name(i):
        return f"{project}-api-{i}"

    def inspect(container):
        return json.loads(call("docker", "inspect", container))[0]

    def ids(count):
        rows = json.loads(call("docker", "inspect", *(name(i + 1) for i in range(count))))
        for number, row in enumerate(rows, 1):
            labels = row["Config"]["Labels"]
            assert labels["com.docker.compose.container-number"] == str(number), labels
            assert labels["com.docker.compose.service"] == "api"
            assert labels["com.docker.compose.project"] == project
        assert len({row["Config"]["Labels"]["com.docker.compose.config-hash"] for row in rows}) == 1
        return [row["Id"] for row in rows]

    def lookup():
        text = call("docker", "exec", reader, "nslookup", "-type=A", "api")
        records = re.findall(r"10\.74\.\d+\.\d+", text)
        return [record for record in records if record != "10.74.0.1"]

    def config(n):
        file.write_text(f"""services:
  api:
    image: alpine
    scale: {n}
    command: sleep 300
    healthcheck:
      test: "test ! -e /tmp/fail"
      interval: 100ms
      retries: 1
  reader:
    image: alpine
    command: sleep 300
    depends_on: {{api: {{condition: service_healthy}}}}
""")

    config(1)
    try:
        compose("up", "-d")
        first = ids(1)[0]
        peer = inspect(reader)["Id"]
        # A later migration failure must remove only the new replica and job.
        config(2)
        with file.open("a") as out:
            out.write("""  migrate:
    image: alpine
    network_mode: none
    command: [sh, -c, "exit 7"]
    depends_on: [api]
  blocked:
    image: alpine
    network_mode: none
    command: sleep 300
    depends_on: {migrate: {condition: service_completed_successfully}}
""")
        assert "DependencyFailed" in compose("up", "-d", "-t", "0", fail=True)
        assert ids(1) == [first] and inspect(reader)["Id"] == peer
        assert len(compose("ps").splitlines()) == 3
        config(3)
        plan = compose("plan")
        assert "keep api\n" in plan and "create api[3]" in plan, plan
        assert compose("up", "-d") == plan
        initial = ids(3)
        assert initial[0] == first and len(set(initial)) == 3
        assert compose("up", "-d").count("keep ") == 4
        answers = [lookup() for _ in range(3)]
        assert len(set(answers[0])) == 3, answers
        assert all(set(a) == set(answers[0]) for a in answers), answers
        assert len({a[0] for a in answers}) == 3, answers

        for scale, error in (("api=5", "InsufficientServiceSlots"),
                             ("missing=1", "UnknownService")):
            assert error in compose("up", "-d", "--scale", scale, fail=True)
        assert ids(3) == initial

        # A non-primary replica must also gate the dependent.
        call("docker", "exec", name(3), "touch", "/tmp/fail")
        for _ in range(40):
            if inspect(name(3))["State"]["Health"]["Status"] == "unhealthy":
                break
            time.sleep(.05)
        assert "DependencyNotHealthy" in compose("up", "-d", fail=True)
        assert ids(3) == initial
        call("docker", "exec", name(3), "rm", "/tmp/fail")
        for _ in range(40):
            if inspect(name(3))["State"]["Health"]["Status"] == "healthy":
                break
            time.sleep(.05)

        call("docker", "rm", "-f", name(2))
        assert len(lookup()) == 2
        assert compose("up", "-d").count("create ") == 1
        repaired = ids(3)
        assert repaired[0::2] == initial[0::2] and repaired[1] != initial[1]
        assert len(lookup()) == 3
        compose("up", "-d", "-t", "0", "--scale=api=2")
        assert ids(2) == repaired[:2] and len(lookup()) == 2
        assert inspect(reader)["Id"] == peer
        # A zero-scale provider has no health barrier. Keep its consumer.
        compose("up", "-d", "-t", "0", "--scale", "api=0")
        assert inspect(reader)["Id"] == peer
        compose("up", "-d", "-t", "0", "--scale", "api=0", "--scale", "reader=0")
        assert len(compose("ps").splitlines()) == 1
        compose("up", "-d")
        prior = ids(3)
        assert compose("restart", "-t", "0", "api").count("restart ") == 3
        assert ids(3) == prior
        config(1)
        assert compose("stop", "-t", "0", "api").count("stop ") == 3
        assert inspect(reader)["State"]["Running"]
        assert compose("down", "-t", "0").count("remove ") == 4
        assert len(compose("ps").splitlines()) == 1
    finally:
        compose("down", "-t", "0")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
    print("Compose replica checks passed")
