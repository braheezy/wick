"""Exercise runtime secrets with synthetic values on a disposable two-slot PIPE pool."""
import argparse
import os
from pathlib import Path
import secrets
import subprocess
import tempfile


def exercise(args, root):
    project = "runtime" + secrets.token_hex(4)
    api, worker = (f"{project}-{service}-1" for service in ("api", "worker"))
    marker = secrets.token_hex(32)
    rotated = secrets.token_hex(24)
    env = dict(os.environ, DOCKER_HOST="unix://" + args.socket)
    env.pop("DOCKER_CONTEXT", None)
    env.pop("WICK_TEST_TOKEN", None)
    wick = str(Path(args.wick).resolve())
    compose = [wick, "compose", "-f", str(root / "compose.yaml")]
    run = [wick, "run", "--rm", "--network", "none"]
    key = root / "key"
    key.write_bytes(marker.encode() + b"\0\n")
    (root / "compose.yaml").write_text(f"""name: {project}
services:
  api:
    image: alpine
    network_mode: none
    command: [sleep, "300"]
    secrets:
      - token
      - {{source: key, target: binary, mode: 0400, uid: "65534"}}
    x-wick-secret-env: {{API_TOKEN: token}}
  worker:
    image: alpine
    network_mode: none
    command: [sleep, "300"]
    secrets: [key]
secrets:
  token: {{environment: WICK_TEST_TOKEN}}
  key: {{file: key}}
""")

    def call(*args, token=None, fail=False):
        context = env if token is None else dict(env, WICK_TEST_TOKEN=token)
        result = subprocess.run(args, env=context, capture_output=True, timeout=45)
        data = result.stdout + result.stderr
        if marker.encode() in data or rotated.encode() in data:
            raise AssertionError("secret leaked into command output")
        if bool(result.returncode) != fail:
            raise AssertionError(data[:512])
        return result.stdout

    call(*compose, "config")
    call(*compose, "plan")
    call(*run, "--secret", f"id=bad,src={key},type=env", "alpine", "true", fail=True)
    try:
        call(*compose, "up", "-d", token=marker)
        call("docker", "exec", api, "sh", "-ec", """
test -n "$API_TOKEN"
test "$API_TOKEN" = "$(cat /run/secrets/token)"
test "$(stat -c '%u:%a:%s' /run/secrets/binary)" = 65534:400:66
test "$(stat -c %a /run/secrets/token)" = 444
if touch /run/secrets/new 2>/dev/null; then exit 1; fi
""")
        call("docker", "exec", worker, "sh", "-ec",
             'test -z "$API_TOKEN"; test ! -e /run/secrets/token; test -s /run/secrets/key')
        call("docker", "restart", "-t", "0", api)
        call("docker", "exec", api, "sh", "-ec",
             'test -n "$API_TOKEN"; test "$API_TOKEN" = "$(cat /run/secrets/token)"; '
             'test "$(stat -c %s /run/secrets/binary)" = 66')
        before = call("docker", "inspect", api)
        if args.stage:
            for path in Path(args.stage).glob("launch*"):
                if marker.encode() in path.read_bytes():
                    raise AssertionError("secret in staged launch")
        if b"keep api" not in call(*compose, "up", "-d"):
            raise AssertionError("expected reuse without resolving secrets")
        call(*compose, "up", "-d", "--force-recreate", fail=True)
        if call("docker", "inspect", api) != before:
            raise AssertionError("missing secret mutated existing container")
        call(*compose, "up", "-d", "--force-recreate", token=rotated)
        key.write_text(rotated)
        call("docker", "exec", api, "sh", "-ec",
             'test "$API_TOKEN" = "$(cat /run/secrets/token)"; test "${#API_TOKEN}" = 48')
    finally:
        call(*compose, "down")
    call(*run, "--secret", f"id=key,src={key},type=env,target=KEY",
         "--secret", "id=token,env=WICK_TEST_TOKEN", "alpine", "sh", "-ec",
         'test -n "$KEY"; test "$KEY" = "$(cat /run/secrets/token)"', token=rotated)
    call(*run, "alpine", "sh", "-ec", 'test -z "$KEY"; test ! -e /run/secrets/token')


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    parser.add_argument("--stage")
    with tempfile.TemporaryDirectory() as tmp:
        exercise(parser.parse_args(), Path(tmp))
    print("Runtime secret checks passed")
