"""Live native Compose build acceptance. Use a disposable Wick pool and named remote builder."""
import argparse
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time


def run(args, root):
    project = "build" + secrets.token_hex(4)
    env = dict(os.environ, DOCKER_HOST="unix://" + args.socket, BUILDX_BUILDER=args.builder)
    env.pop("DOCKER_CONTEXT", None)
    config = root / "compose.yaml"
    api = root / "api"
    api.mkdir()
    marker = api / "marker"
    marker.write_text("before")
    dockerfile = root / "Basefile"
    base = ("FROM alpine@sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a AS runtime\n"
            'CMD ["sleep", "600"]\n')
    dockerfile.write_text(base)
    config.write_text(f"""name: {project}
services:
  api:
    image: wick-probe/{project}:dev
    depends_on: [base]
    build:
      context: ./api
      dockerfile_inline: |
        FROM foundation
        COPY marker /marker
      additional_contexts: [foundation=service:base]
      tags: [wick-probe/{project}:alias]
  base:
    build:
      context: .
      dockerfile: Basefile
      target: runtime
""")

    def invoke(*argv, fail=False):
        result = subprocess.run(argv, capture_output=True, text=True, env=env, timeout=150)
        if (result.returncode != 0) != fail or result.returncode < 0:
            raise RuntimeError(argv, result.stdout, result.stderr)
        return result.stderr if fail else result.stdout

    def compose(*argv, **kwargs):
        start = time.monotonic()
        output = invoke(args.wick, "compose", "-f", config, *argv, **kwargs)
        print(*argv, round(1000 * (time.monotonic() - start)), "ms", flush=True)
        return output

    def ids():
        return [json.loads(invoke("docker", "inspect", project + "-" + key + "-1"))[0]["Id"]
                for key in ("base", "api")]

    def read():
        return invoke("docker", "exec", project + "-api-1", "cat", "/marker")

    assert "BuildRequired" in compose("up", "-d", "--no-build", fail=True)
    assert "build api" in compose("plan")
    assert "build base" in compose("--dry-run", "up", "-d")
    assert "BuildRequired" in compose("up", "-d", "--no-build", fail=True)
    try:
        first = compose("up", "-d")
        assert first.count("build ") == 2 and first.index("start base") < first.index("start api")
        before = ids()
        assert read() == "before"
        assert compose("up", "-d").count("keep ") == 2
        assert compose("up", "--build", "-d").count("keep ") == 2
        assert ids() == before
        marker.write_text("after")
        assert compose("up", "-d", "--no-build").count("keep ") == 2
        assert read() == "before"
        update = compose("up", "-d", "--build")
        after = ids()
        assert "keep base" in update and "stop api" in update, update
        assert before[0] == after[0] and before[1] != after[1] and read() == "after"
        images = json.loads(invoke("docker", "image", "inspect", f"wick-probe/{project}:alias"))
        assert f"wick-probe/{project}:dev" in images[0]["RepoTags"]
        dockerfile.write_text("INVALID instruction\n")
        assert "BuildFailed" in compose("up", "-d", "--build", fail=True)
        assert ids() == after and read() == "after"
        dockerfile.write_text(base)
        assert compose("build", "--builder", args.builder, "base") == "build base\n"
        assert ids() == after
        original = config.read_text()
        config.write_text(original + f"""  extra:
    build:
      context: .
      dockerfile: Extra
      args: [MODE=default]
""")
        (root / "Extra").write_text("FROM scratch\nARG MODE\nCOPY $MODE /value\n")
        (root / "override").write_text("arg override")
        try:
            built = compose("--parallel", "1", "build", "--parallel=false", "--no-cache",
                            "--build-arg=MODE=override")
            assert built.count("build ") == 3 and ids() == after
            invoke("docker", "image", "inspect", project + "-extra")
        finally:
            config.write_text(original)
    finally:
        compose("down")
    print("Verified linked images, cache reuse, selective replacement and failure isolation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("builder")
    parser.add_argument("--wick", default="zig-out/bin/wick")
    if not __debug__:
        raise RuntimeError("enable Python assertions")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(parser.parse_args(), Path(directory))
