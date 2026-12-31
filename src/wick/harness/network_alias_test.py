"""Exercise aliases in a disposable managed engine, including DNS and lifecycle."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])

    def run(*args, fail=False, prefix=(wick,)):
        result = subprocess.run([*prefix, *args], cwd=home, env=env, timeout=90,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    def aliases(container, network):
        row = json.loads(run("inspect", container))[0]
        return row["NetworkSettings"]["Networks"][network]["Aliases"]

    def lookup(name, fail=False):
        run("exec", "peer", "nslookup", name, fail=fail)

    try:
        run("network", "create", "team")
        run("run", "-d", "--network", "team", "--name", "peer", "busybox:1.37", "sleep", "300")
        docker = ("docker", "-H", run("engine", "socket"))
        for prefix in ((wick,), docker):
            for command in (("create",), ("container", "create"),
                            ("run", "-d"), ("container", "run", "-d")):
                for spelling in ("--net-alias", "--network-alias"):
                    identifier = run(*command, "--network", "team", "--name", "target",
                                     spelling, "first", "--network-alias", "second",
                                     "busybox:1.37", "sleep", "300", prefix=prefix)
                    assert {"target", "first", "second"} <= set(aliases(identifier, "team"))
                    if "create" in command:
                        run("start", identifier)
                    lookup("first")
                    lookup("second")
                    run("stop", "-t", "0", identifier)
                    lookup("first", fail=True)
                    run("start", identifier)
                    lookup("first")
                    run("rm", "-f", identifier)
                    lookup("second", fail=True)
        run("rm", "-f", "peer")
        run("network", "rm", "team")
        Path(home, "compose.yaml").write_text("""
services:
  peer: {image: 'busybox:1.37', command: [sleep, '300']}
  app:
    image: busybox:1.37
    command: [sleep, '300']
    networks:
      default: {aliases: [web, api]}
""")
        stack = ("compose", "-p", "aliases")
        run(*stack, "up", "-d", "peer")
        for flag in ((), ("--use-aliases=false",), ("--use-aliases",)):
            row = run(*stack, "run", "-d", "--name", "job", *flag, "app")
            configured = set(aliases(row, "aliases_default"))
            enabled = flag == ("--use-aliases",)
            for name in ("app", "web", "api"):
                assert (name in configured) == enabled, configured
                run(*stack, "exec", "-T", "peer", "nslookup", name, fail=not enabled)
            run("rm", "-f", row)
        run(*stack, "up", "-d", "app")
        run(*stack, "exec", "-T", "peer", "nslookup", "web")
        original = run(*stack, "ps", "-q", "app")
        run(*stack, "up", "-d", "app")
        assert run(*stack, "ps", "-q", "app") == original
        config = Path(home, "compose.yaml")
        config.write_text(config.read_text().replace("[web, api]", "[changed, api]"))
        run(*stack, "up", "-d", "app")
        replacement = run(*stack, "ps", "-q", "app")
        assert replacement != original
        assert "changed" in aliases(replacement, "aliases_default")
        run(*stack, "exec", "-T", "peer", "nslookup", "changed")
        run(*stack, "exec", "-T", "peer", "nslookup", "web", fail=True)
        run(*stack, "down", "-t", "0")
    finally:
        run("engine", "stop")
print("Docker and Compose alias DNS, inspect, start, stop and removal passed")
