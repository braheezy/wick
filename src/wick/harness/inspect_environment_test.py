"""Check effective Config.Env through Wick and stock Docker CLI."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
docker_binary = Path(shutil.which("docker")).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], WICK_INHERITED="host-value",
               WICK_SECRET_SOURCE="synthetic-inspect-secret")
    root = Path(home)
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    (root / "values.env").write_text("WICK_FILE=file\nWICK_INHERITED\nWICK_MISSING\nWICK_EMPTY=old\n")
    (root / "compose.yaml").write_text("""services:
  app:
    image: alpine
    network_mode: none
    command: [sleep, "300"]
    environment:
      WICK_VISIBLE: configured
      WICK_EMPTY: ""
    x-wick-secret-env:
      WICK_RUNTIME_SECRET: token
secrets:
  token:
    environment: WICK_SECRET_SOURCE
""")

    def run(*args, prefix=(wick,), fail=False, environ=None, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env if environ is None else environ,
                                text=True, capture_output=True, timeout=timeout)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stderr)
        return result.stdout.strip()

    def entries(values):
        assert all("=" in value for value in values), values
        return dict(value.split("=", 1) for value in values)

    def inspect_env(container, expected, clients):
        for client in clients:
            raw = run("inspect", container, prefix=client)
            assert env["WICK_SECRET_SOURCE"] not in raw
            row = json.loads(raw)[0]
            actual = row["Config"]["Env"]
            assert len(actual) == len(expected) and entries(actual) == expected, actual
            assert json.loads(run("inspect", "-f", "{{json .Config.Env}}", container,
                                  prefix=client)) == actual

    try:
        run("pull", "alpine")
        docker = (docker_binary, "-H", run("engine", "socket"))
        clients = ((wick,), docker)
        defaults = entries(json.loads(run("image", "inspect", "alpine"))[0]["Config"]["Env"])
        assert "PATH" in defaults, defaults
        no_path = {key: value for key, value in env.items() if key != "PATH"}
        large = "x" * 8000 + "\x01" * 800
        flags = ("--env-file", "values.env", "-e", "WICK_FILE=explicit", "-e", "WICK_EMPTY=",
                 "-e", "WICK_ESCAPED=two words\n\t\"\\=é", "-e", "WICK_LARGE=" + large,
                 "-e", "PATH")
        expected = {**defaults, "WICK_FILE": "explicit", "WICK_EMPTY": "",
                    "WICK_INHERITED": "host-value", "WICK_ESCAPED": 'two words\n\t"\\=é',
                    "WICK_LARGE": large}
        del expected["PATH"]

        for client in clients:
            container = run("create", "alpine", prefix=client)
            inspect_env(container, defaults, clients)
            run("rm", container, prefix=client)

            container = run("container", "create", *flags, "alpine", "/bin/sleep", "300",
                            prefix=client, environ=no_path)
            inspect_env(container, expected, clients)
            run("start", container, prefix=client)
            inspect_env(container, expected, clients)
            assert run("exec", "-e", "WICK_FILE=exec", container, "/bin/printenv",
                       "WICK_FILE", prefix=client) == "exec"
            inspect_env(container, expected, clients)
            run("restart", "-t", "0", container, prefix=client)
            inspect_env(container, expected, clients)
            run("stop", "-t", "0", container, prefix=client)
            inspect_env(container, expected, clients)
            run("rm", container, prefix=client)

            # An oversized encoded environment must fail without occupying
            # a slot or contaminating a subsequent create.
            run("create", "-e", "TOO_BIG=" + "x" * (16 * 1024), "alpine", fail=True, prefix=client)
            assert not run("ps", "-aq")
            container = run("create", "alpine", prefix=client)
            inspect_env(container, defaults, clients)
            run("rm", container, prefix=client)

        container = run("run", "-d", "--restart=on-failure:1", "-e", "WICK_RETRY=yes",
                        "alpine", "false")
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            row = json.loads(run("inspect", container))[0]
            if row["State"]["Status"] == "exited":
                break
            time.sleep(.05)
        assert row["RestartCount"] == 1 and row["State"]["Status"] == "exited", row
        inspect_env(container, {**defaults, "WICK_RETRY": "yes"}, clients)
        run("rm", container)

        stack = ("compose", "-p", "inspect-env")
        run(*stack, "up", "-d")
        container = run(*stack, "ps", "-q", "app")
        expected = {**defaults, "WICK_VISIBLE": "configured", "WICK_EMPTY": ""}
        inspect_env(container, expected, clients)
        run("exec", container, "sh", "-ec",
            'test "$WICK_RUNTIME_SECRET" = synthetic-inspect-secret && test "$WICK_VISIBLE" = configured')
        assert "WICK_RUNTIME_SECRET" not in entries(json.loads(run("inspect", container))[0]["Config"]["Env"])
        run(*stack, "restart", "-t", "0", "app")
        inspect_env(container, expected, clients)
        run("exec", container, "sh", "-ec", 'test "$WICK_RUNTIME_SECRET" = synthetic-inspect-secret')
        run(*stack, "down", "-t", "0")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified container Config.Env, image defaults, unsets, lifecycle, bounds and runtime secret exclusion")
