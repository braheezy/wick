"""Check resource reporting against a disposable Wick pool with Alpine."""
import argparse
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile


def exercise(args, root):
    project = "res" + secrets.token_hex(4)
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("COMPOSE_", "DOCKER_CONTEXT"))}
    env["DOCKER_HOST"] = "unix://" + args.socket
    file = root / "compose.yaml"

    def run(*command):
        return subprocess.check_output([args.wick, *command], env=env, text=True, timeout=45)

    def compose(*command):
        return run("compose", "-p", project, "-f", str(file), *command)

    def up(*flags):
        lines = compose("up", "-d", "--progress=json", *flags).splitlines()
        rows = [json.loads(line) for line in lines]
        return [(r["action"], r["name"], r["detail"]) for r in rows
                if r["action"] in ("volume", "network")]

    definition = """services:
  db:
    image: alpine
    command: sleep 300
    volumes: [data:/data, logs:/logs]
  web:
    image: alpine
    command: sleep 300
    volumes: [data:/shared]
volumes:
  data:
  logs:
"""
    network = project + "_default"
    data, logs = project + "_data", project + "_logs"
    file.write_text(definition)
    try:
        initial = up()
        assert initial == [("network", network, "Connected"), ("volume", data, "Created"),
                           ("volume", logs, "Created")], initial
        reused = [(kind, name, "Reused") for kind, name, _ in initial]
        assert up() == reused
        assert compose("up", "-d", "--progress=plain") == "keep db\nkeep web\n"
        compose("stop", "-t", "0")
        assert up() == reused
        file.write_text(definition.replace("data:/data, logs:/logs", "data:/data"))
        assert up("--no-recreate") == reused
        compose("down", "-t", "0")
        assert up() == [initial[0], reused[1]]
        compose("down", "-t", "0")
        file.write_text("services: {job: {image: alpine, network_mode: none, command: sleep 300}}\n")
        assert up() == []
    finally:
        compose("down", "-t", "0")
        for name in (data, logs):
            run("volume", "rm", name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    with tempfile.TemporaryDirectory() as directory:
        exercise(parser.parse_args(), Path(directory))
    print("Compose startup resource checks passed")
