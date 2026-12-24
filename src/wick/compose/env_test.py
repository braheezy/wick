"""Check Compose environment resolution against a disposable Wick pool."""
import argparse
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile


def exercise(args, directory):
    project = "env" + secrets.token_hex(4)
    name = project + "-app-1"
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("COMPOSE_", "WICK_TEST_", "DOCKER_CONTEXT"))}
    env.update(DOCKER_HOST="unix://" + args.socket, WICK_TEST_HOST="shell")
    compose = [str(Path(args.wick).resolve()), "compose", "-f", str(directory / "compose.yaml")]

    def call(*command, fail=False):
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=45)
        if bool(result.returncode) != fail:
            raise AssertionError((command, result.returncode, result.stderr))
        return result.stdout

    (directory / ".env").write_text(
        f"COMPOSE_PROJECT_NAME={project}\nWICK_TEST_HOST=file\nWICK_TEST_PROJECT=project\n"
    )
    (directory / "compose.yaml").write_text("""services:
  app:
    image: "${WICK_TEST_IMAGE:-alpine}"
    network_mode: none
    command: sleep 300
    env_file:
      - base.env
      - {path: optional.env, required: false}
      - {path: raw.env, format: raw}
    environment:
      WICK_TEST_HOST:
      WICK_TEST_EMPTY: ""
      WICK_TEST_UNSET:
      WICK_TEST_OVERRIDE: "${WICK_TEST_PROJECT:?missing}"
      WICK_TEST_LITERAL: "$$HOME"
      WICK_TEST_NAME: "$COMPOSE_PROJECT_NAME"
""")
    base = directory / "base.env"
    base.write_text("WICK_TEST_OVERRIDE=old\nWICK_TEST_UNSET=file\nWICK_TEST_COPY=$WICK_TEST_HOST\n")
    (directory / "raw.env").write_text('WICK_TEST_RAW="$HOME" # literal\n')

    def check():
        data = call("docker", "exec", name, "/usr/bin/env")
        return dict(entry.split("=", 1) for entry in data.splitlines() if entry.startswith("WICK_TEST_"))

    try:
        call(*compose, "up", "-d")
        expected = dict(WICK_TEST_HOST="shell", WICK_TEST_EMPTY="", WICK_TEST_OVERRIDE="project",
                        WICK_TEST_LITERAL="$HOME", WICK_TEST_RAW='"$HOME" # literal',
                        WICK_TEST_NAME=project, WICK_TEST_COPY="shell")
        assert check() == expected
        before = json.loads(call("docker", "inspect", name))[0]["Id"]
        base.write_text("WICK_TEST_COPY=shell\nWICK_TEST_OVERRIDE=ignored\n")
        assert "keep app" in call(*compose, "up", "-d")
        base.unlink()
        call(*compose, "up", "-d", fail=True)
        assert json.loads(call("docker", "inspect", name))[0]["Id"] == before
        base.write_text("WICK_TEST_COPY=changed\n")
        call(*compose, "up", "-d")
        expected["WICK_TEST_COPY"] = "changed"
        assert check() == expected
    finally:
        base.touch()
        call(*compose, "down")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
    print("Compose environment checks passed")
