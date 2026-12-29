"""Verify the Compose run recreation policy for direct and transitive dependencies."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    root = Path(home)
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    project = "run-recreate"
    stack = ("compose", "-p", project)
    one_off = (*stack, "run", "--rm", "-T", "--name", "recreate-job")

    def save(revision):
        services = {name: {"image": "alpine", "environment": {"REVISION": revision},
                           "command": ["sleep", "300"], "stop_grace_period": "1s"}
                    for name in ("app", "dep", "db")}
        services["app"]["depends_on"] = ["dep"]
        services["dep"]["depends_on"] = ["db"]
        (root / "compose.yaml").write_text(json.dumps({"services": services}))

    def run(*args, prefix=(wick,), fail=False, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=timeout)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    def name(service):
        return f"{project}-{service}-1"

    def inspect(service, prefix=(wick,)):
        return json.loads(run("inspect", name(service), prefix=prefix))[0]

    def verify(service, revision, expected_id=None):
        row = inspect(service)
        assert row["State"]["Running"], row
        if expected_id is not None:
            assert row["Id"] == expected_id, row
        assert run("exec", name(service), "printenv", "REVISION") == revision, row
        assert f"REVISION={revision}" in row["Config"]["Env"], row
        return row["Id"]

    def temporary(*flags):
        output = run(*one_off, *flags, "app", "sh", "-ec", 'printf "%s " "$REVISION"; hostname')
        revision, hostname = output.split()
        assert revision == "after", output
        run("inspect", "recreate-job", fail=True)
        return hostname

    save("before")
    try:
        run("pull", "alpine")
        run(*stack, "up", "-d", "app")
        original = {service: verify(service, "before") for service in ("app", "dep", "db")}
        original_hostname = run("exec", name("app"), "hostname")

        save("after")
        first = temporary("--no-recreate")
        assert first != original_hostname
        for service, identifier in original.items():
            verify(service, "before", identifier)

        run(*stack, "stop", "-t", "0", "dep", "db")
        assert not inspect("dep")["State"]["Running"] and not inspect("db")["State"]["Running"]
        second = temporary("--no-recreate")
        assert second not in (first, original_hostname)
        for service, identifier in original.items():
            verify(service, "before", identifier)

        # A regular run still reconciles changed dependencies.
        third = temporary()
        assert third not in (first, second, original_hostname)
        replaced = {service: verify(service, "after") for service in ("dep", "db")}
        assert all(replaced[service] != original[service] for service in replaced)
        verify("app", "before", original["app"])

        # --no-deps skips the dependency closure even with --no-recreate.
        run("rm", "-f", name("dep"), name("db"))
        temporary("--no-deps", "--no-recreate")
        for service in ("dep", "db"):
            run("inspect", name(service), fail=True)
        verify("app", "before", original["app"])

        # Missing dependencies still start under the preservation policy.
        temporary("--no-recreate")
        created = {service: verify(service, "after") for service in ("dep", "db")}
        assert all(created[service] != replaced[service] for service in created)
        docker = ("docker", "-H", run("engine", "socket"))
        for service, identifier in created.items():
            assert inspect(service, docker)["Id"] == identifier

        assert run(*one_off, "app", "echo", "--no-recreate") == "--no-recreate"
        run(*stack, "up", "-d", "app")
        assert verify("app", "after") != original["app"]
        for service, identifier in created.items():
            verify(service, "after", identifier)
        run(*stack, "down", "-t", "0")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified Compose run no-recreate, dependency reuse/resume, missing dependencies and cleanup")
