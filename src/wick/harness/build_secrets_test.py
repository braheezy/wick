"""Check build-session secrets with synthetic data on a disposable Wick pool."""
import argparse
import gzip
import io
import json
import os
from pathlib import Path
import secrets
import subprocess
import tarfile
import tempfile


def exercise(args, root):
    project = "grant" + secrets.token_hex(4)
    marker = secrets.token_hex(32).encode()
    env = dict(os.environ, DOCKER_HOST="unix://" + args.socket,
               BUILDX_BUILDER=args.builder, WICK_PROBE_VALUE=marker.decode())
    for key in ("DOCKER_CONTEXT", "BUILDKIT_HOST", "WICK_PROBE_UNSET"):
        env.pop(key, None)
    wick = str(Path(args.wick).resolve())
    app = root / "app"
    app.mkdir()
    token = root / "test key"
    token.write_bytes(marker)
    base = "FROM alpine@sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a\n"
    (app / "Dockerfile").write_text(base + r"""
RUN --mount=type=secret,id=key,required=true,mode=0400 --mount=type=secret,id=cred,env=ACCESS,required=true test -n "$ACCESS" && test "$(cat /run/secrets/key)" = "$ACCESS" && test "$(stat -c %a /run/secrets/key)" = 400
RUN test ! -e /run/secrets/key && test -z "$ACCESS"
CMD ["sh","-c","test ! -e /run/secrets/key && test -z \"$ACCESS\" && echo clean"]
""")
    (app / "Sibling").write_text(base + r"""
RUN --mount=type=secret,id=key --mount=type=secret,id=cred test ! -e /run/secrets/key && test ! -e /run/secrets/cred
CMD ["echo", "clean"]
""")
    inline_file = (app / "Dockerfile").read_text().replace("$", "$$")
    indented = "\n".join("        " + line for line in inline_file.splitlines())
    config = root / "compose.yaml"
    config.write_text(f"""name: {project}
services:
  api:
    command: ["sleep", "300"]
    build:
      context: ./app
      dockerfile_inline: |
{indented}
      secrets: [key, {{source: envkey, target: cred}}]
  sibling:
    command: ["sleep", "300"]
    build: {{context: ./app, dockerfile: Sibling}}
secrets:
  key: {{file: ./test key}}
  envkey: {{environment: WICK_PROBE_VALUE}}
  unused: {{environment: WICK_PROBE_UNSET}}
""")

    def invoke(*argv, fail=False):
        result = subprocess.run(argv, cwd=app, env=env, capture_output=True, timeout=120)
        if marker in result.stdout or marker in result.stderr:
            raise AssertionError("secret in command output")
        if (result.returncode != 0) != fail or result.returncode < 0:
            raise RuntimeError(argv, result.returncode, result.stderr[-1500:])
        return result.stderr if fail else result.stdout

    def compose(*argv, **kwargs):
        return invoke(wick, "compose", "-f", config, *argv, **kwargs)

    def clean(image):
        assert invoke("docker", "run", "--rm", "--pull", "never", image) == b"clean\n"
        invoke("docker", "image", "inspect", image)
        archive = invoke("docker", "image", "save", image)
        with tarfile.open(fileobj=io.BytesIO(archive)) as saved:
            record, = json.load(saved.extractfile("manifest.json"))
            assert record["Layers"]
            for path in record["Layers"]:
                layer = saved.extractfile(path).read()
                if layer.startswith(b"\\x1f\\x8b"):
                    layer = gzip.decompress(layer)
                if marker in layer:
                    raise AssertionError("secret in unpacked image layer")

    direct = ["--no-cache", "--secret", f"id=key,src={token}",
              "--secret", "id=cred,env=WICK_PROBE_VALUE"]
    for client, suffix in ((wick, "wick"), ("docker", "stock")):
        tag = f"wick-probe/{project}:{suffix}"
        invoke(client, "build", *direct, "-t", tag, ".")
        clean(tag)
    invoke(wick, "build", "--no-cache", "-t", project + "-missing", ".", fail=True)
    compose("config")
    printed = json.loads(compose("build", "--print"))
    api, sibling = printed["target"].values()
    assert api["secret"] == [{"id": "key", "src": str(token)},
                             {"id": "cred", "env": "WICK_PROBE_VALUE"}]
    assert "secret" not in sibling
    compose("build", "--no-cache")
    clean(project + "-api")
    clean(project + "-sibling")
    try:
        compose("up", "-d", "--build")
        api_name = project + "-api-1"
        invoke("docker", "inspect", api_name)
        invoke("docker", "exec", api_name, "sh", "-c",
               'test ! -e /run/secrets/key && test -z "$ACCESS$WICK_PROBE_VALUE"')
        del env["WICK_PROBE_VALUE"]
        assert b"MissingSecretEnvironment" in compose("build", "api", fail=True)
        token.unlink()
        compose("config")
        compose("build", "--print")
        compose("--dry-run", "build")
        compose("build", "sibling")
        assert b"FileNotFound" in compose("up", "-d", "--build", fail=True)
        assert compose("up", "-d").count(b"keep ") == 2
    finally:
        compose("down")
    print("Verified secret delivery, target isolation, missing inputs and clean image exports")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("builder")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    if not __debug__:
        raise RuntimeError("enable Python assertions")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(parser.parse_args(), Path(directory))
