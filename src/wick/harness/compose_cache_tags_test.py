"""Exercise local Compose cache tags with two independent offline workers."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(client, archive, root):
    context = root / "app"
    context.mkdir()
    (context / "Dockerfile").write_text("FROM scratch\nCOPY data /data\n")
    index = root / "cache/index.json"

    def build(home, setting):
        (context / "compose.yaml").write_text(f"""name: cachetest
services:
  app:
    build:
      context: .
      {setting}
""")
        result = subprocess.run([client, "compose", "build", "app"], cwd=context,
                                env=home, capture_output=True, text=True, timeout=90)
        if result.returncode:
            raise RuntimeError(result.stderr)
        return result.stderr

    for worker in ("writer", "reader"):
        home = root / worker
        state = home / ".wick"
        state.mkdir(parents=True, mode=0o700)
        env = dict(PATH=os.environ["PATH"], HOME=str(home))
        subprocess.run([client, "engine", "provision", state / "cache.ext4",
                        "--archive", archive, "--gib", "1"], env=env, check=True, timeout=90)
        try:
            if worker == "writer":
                for tag in ("one", "two"):
                    (context / "data").write_text(tag)
                    build(env, f'cache_to: ["type=local,dest=../cache,tag={tag}"]')
                entries = json.loads(index.read_text())["manifests"]
                tags = {v["annotations"]["org.opencontainers.image.ref.name"]: v["digest"] for v in entries}
                assert len(entries) == 2 and tags.keys() == {"one", "two"} and tags["one"] != tags["two"], tags
            else:
                before = index.read_bytes()
                output = build(env, 'cache_from: ["type=local,src=../cache,tag=two"]')
                assert any("CACHED" in line and "COPY data" in line for line in output.splitlines()), output
                assert index.read_bytes() == before
        finally:
            subprocess.run([client, "engine", "stop"], env=env, check=True, timeout=60)
    print("Verified independent Compose cache tags and cold-worker reuse")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(directory))
