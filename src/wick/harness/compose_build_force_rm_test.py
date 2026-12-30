"""Verify legacy Compose force-rm flags on a disposable engine."""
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
    (project / "compose.yaml").write_text("""name: force-rm-probe
services:
  app:
    image: test/force-rm:dev
    build: .
""")
    dockerfile = project / "Dockerfile"
    dockerfile.write_text("FROM scratch\nCOPY marker /marker\n")
    marker = project / "marker"

    def cli(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=project, env=env,
                                capture_output=True, text=True, timeout=120)
        assert (result.returncode != 0) == fail and result.returncode >= 0, result
        return result.stdout

    flags = ("--force-rm", "--force-rm=true", "--force-rm=false")
    baseline = cli("compose", "--dry-run", "build", "app")
    for flag in flags:
        assert cli("compose", "--dry-run", "build", flag, "app") == baseline
    cli("compose", "build", "--force-rm=invalid", "app", fail=True)
    assert not (root / ".wick").exists()

    def image_id():
        return json.loads(cli("image", "inspect", "test/force-rm:dev"))[0]["Id"]

    try:
        previous = None
        for flag in flags:
            marker.write_text(flag)
            cli("compose", "build", flag, "app")
            current = image_id()
            assert current != previous
            cli("compose", "build", flag, "app")
            assert image_id() == current
            marker.unlink()
            cli("compose", "build", flag, "app", fail=True)
            assert image_id() == current
            assert not cli("ps", "-aq").strip()
            previous = current
        marker.write_text("recovered")
        cli("compose", "build", "--force-rm", "app")
        assert image_id() != previous
        assert not cli("ps", "-aq").strip()
    finally:
        cli("engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(str(Path(sys.argv[1]).resolve()), Path(directory))
