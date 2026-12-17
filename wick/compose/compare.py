"""Compare complete config models without starting Docker Engine or a VM."""

import difflib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

CASES = {
    "resources": """name: trial
services:
  web:
    image: alpine
    working_dir: /src
    ports: ["127.0.0.1:18000:8080"]
    volumes: ["./src:/src:ro"]
  db:
    image: alpine
    volumes: ["data:/data"]
volumes:
  data:
""",
    "pair": """name: Demo_Project
services:
  web:
    image: alpine:3
    command: ["echo", "hi"]
    environment: ["MODE=test", "QUERY=a=b"]
    depends_on: [db]
  db:
    image: redis
    environment: {REGION: west}
""",
    "isolated": """services:
  worker:
    image: alpine
    network_mode: none
    entrypoint: ["/bin/sh", "-c"]
    command: ["echo ok"]
""",
    "json": '{"services":{"example":{"image":"alpine","command":[]}}}',
    "override": "name: fromfile\nservices: {one: {image: alpine}, two: {image: alpine}}",
}

INVALID = {
    "undefined-volume": "services: {web: {image: alpine, volumes: ['missing:/data']}}",
    "cycle": "services: {a: {image: x, depends_on: [b]}, b: {image: x, depends_on: [a]}}",
    "missing": "services: {web: {image: alpine, depends_on: [db]}}",
    "typo": "services: {web: {imgae: alpine}}",
    "duplicate": "services: {web: {image: alpine, image: redis}}",
    "malformed": "services: [",
}


def invoke(cli, args, cwd, invalid=False):
    env = {k: v for k, v in os.environ.items() if not k.startswith("COMPOSE_")}
    result = subprocess.run(
        [*cli, *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=15
    )
    if invalid:
        if result.returncode <= 0 or result.stdout:
            raise AssertionError((cli, args, result))
    elif result.returncode:
        raise AssertionError((cli, args, result.stderr))
    return result.stdout


def compare(wick, cwd):
    docker = ["docker", "compose"]
    print(invoke(docker, ["version"], cwd).strip(), flush=True)
    file = cwd / "compose.yaml"
    for name, text in CASES.items():
        file.write_text(text)
        args = ["-p", "override", "-f", file.name] if name == "override" else []
        for flags in (["--format", "json"], ["--services"], ["--images"], ["-q"]):
            command = [*args, "config", *flags]
            outputs = [invoke(cli, command, cwd) for cli in (docker, wick)]
            if flags[0] == "--format":
                outputs = [json.dumps(json.loads(s), sort_keys=True, indent=2) for s in outputs]
            else:
                outputs = ["\n".join(sorted(s.splitlines())) for s in outputs]
            if outputs[0] != outputs[1]:
                diff = difflib.unified_diff(*(s.splitlines() for s in outputs), "docker", "wick")
                raise AssertionError(f"{name} {flags}\n" + "\n".join(diff))
    for name, text in INVALID.items():
        file.write_text(text)
        for cli in (docker, wick):
            invoke(cli, ["config", "--format", "json"], cwd, invalid=True)
    print(f"Matched {len(CASES)} projects across 4 config modes and {len(INVALID)} errors")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        compare([str(Path(sys.argv[1]).resolve()), "compose"], Path(directory))
