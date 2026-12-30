"""Verify Compose up dependency recreation on a disposable Wick engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    root = Path(home)
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    stack = ("compose", "-p", "recreate-deps")
    flag = "--always-recreate-deps"
    services = {name: {"image": "alpine", "command": ["sleep", "300"],
                       "stop_grace_period": "1s"}
                for name in ("app", "dep", "db", "other")}
    services["app"]["depends_on"] = ["dep"]
    services["dep"].update(depends_on=["db"], scale=2)
    (root / "compose.yaml").write_text(json.dumps({"services": services}))

    def run(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=120)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    def identities():
        result = {}
        for service in services:
            for replica in range(1, services[service].get("scale", 1) + 1):
                key = (service, replica)
                name = f"recreate-deps-{service}-{replica}"
                row = json.loads(run("inspect", name))[0]
                assert row["State"]["Running"], row
                result[key] = row["Id"]
        return result

    def changed(previous, expected):
        current = identities()
        assert {key[0] for key in current if current[key] != previous[key]} == set(expected)
        for key, identifier in current.items():
            assert (identifier != previous[key]) == (key[0] in expected), (key, current)
        return current

    # Invalid options must fail before engine startup, regardless of ordering.
    for flags in ((flag, "--no-recreate"), ("--no-recreate", flag), (flag + "=invalid",)):
        run(*stack, "up", "-d", *flags, "app", fail=True)
    assert not (root / ".wick").exists()
    run(*stack, "plan", "--offline", flag, "app")
    try:
        run(*stack, "pull")
        run(*stack, "up", "-d")
        original = identities()
        run(*stack, "up", "-d")
        changed(original, ())
        preview = json.loads(run(*stack, "plan", "--format=json", flag, "app"))
        replaced = {(step["service"], step["replica"]) for step in preview["steps"]
                    if step["replacement"] == "forced"}
        assert replaced == {("dep", 1), ("dep", 2), ("db", 1)}, preview
        dry = run(*stack, "up", "-d", "--dry-run", flag, "app")
        assert "create dep" in dry and "create db" in dry and "create app" not in dry, dry
        changed(original, ())
        run(*stack, "up", "-d", flag, "app")
        current = changed(original, ("dep", "db"))
        run(*stack, "up", "-d", flag + "=false", "app")
        changed(current, ())
        run(*stack, "up", "-d", flag, "--no-deps", "app")
        changed(current, ())
        run(*stack, "up", "-d", flag)
        changed(current, ())
        run(*stack, "up", "-d", flag, "app", "dep")
        current = changed(current, ("db",))
        run(*stack, "up", "-d", flag, "--force-recreate", "app")
        current = changed(current, ("app", "dep", "db"))
        run(*stack, "up", "-d", "app")
        changed(current, ())
        run(*stack, "down", "-t", "0")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified Compose up dependency recreation, selection, previews and cleanup")
