"""Exercise legacy Compose build compression flags on a disposable engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run(wick, root):
    env = dict(PATH=os.environ["PATH"], HOME=str(root))
    project = root / "project"
    project.mkdir()
    (project / "compose.yaml").write_text("""name: compress-probe
services:
  app:
    image: test/compress:dev
    build: .
""")
    (project / "Dockerfile").write_text("FROM scratch\nCOPY marker /marker\n")
    marker = project / "marker"

    def cli(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=project, env=env,
                                capture_output=True, text=True, timeout=120)
        assert (result.returncode != 0) == fail, result
        return result.stdout

    flags = ("--compress", "--compress=true", "--compress=false")
    baseline = cli("compose", "--dry-run", "build", "app")
    for flag in flags:
        assert cli("compose", "--dry-run", "build", flag, "app") == baseline
    cli("compose", "build", "--compress=invalid", "app", fail=True)
    assert not (root / ".wick").exists()
    try:
        previous = None
        for flag in flags:
            marker.write_text(flag)
            cli("compose", "build", flag, "app")
            image = json.loads(cli("image", "inspect", "test/compress:dev"))[0]
            assert image["Id"] != previous
            previous = image["Id"]
        assert not cli("ps", "-aq").strip()
    finally:
        cli("engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(str(Path(sys.argv[1]).resolve()), Path(directory))
