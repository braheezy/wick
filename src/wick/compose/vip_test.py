"""Ensure native Compose rejects deploy settings before opening an engine socket."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def exercise(args, root):
    file = root / "compose.yaml"
    env = dict(os.environ, DOCKER_HOST="unix://" + str(root / "absent.sock"))
    client = [args.wick, "compose", "-p", "deploycheck", "-f", str(file)]
    for deploy in ({"replicas": 2, "endpoint_mode": "vip"}, {"mode": "replicated"},
                   {"replicas": 0}, {"resources": {"limits": {"memory": "128M"}}}):
        api = dict(image="busybox", deploy=deploy, ports=["127.0.0.1:19080:8080"])
        file.write_text(json.dumps(dict(services=dict(api=api))))
        for command in (["config"], ["up", "-d"]):
            result = subprocess.run(client + command, env=env, capture_output=True,
                                    text=True, timeout=10)
            if result.returncode != 1 or "deploy" not in result.stderr or "does not yet support" not in result.stderr:
                raise AssertionError((command, deploy, result.stderr))
    print("Compose rejected deploy before engine access")

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--wick", required=True)
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
