"""Exercise Compose classic-builder memory flags on a disposable engine."""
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
    (project / "compose.yaml").write_text("""name: memory-probe
services:
  app:
    image: test/memory:dev
    build: .
""")
    (project / "Dockerfile").write_text("FROM scratch\nCOPY marker /marker\n")
    marker = project / "marker"

    def cli(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=project, env=env,
                                capture_output=True, text=True, timeout=120)
        assert (result.returncode != 0) == fail and result.returncode >= 0, result
        return result.stdout

    flags = (("--memory", "0"), ("--memory=64m",), ("-m", "1.5GiB"), ("-m32MB",))
    baseline = cli("compose", "--dry-run", "build", "app")
    for flag in flags:
        assert cli("compose", "--dry-run", "build", *flag, "app") == baseline
    cli("compose", "build", "--memory=invalid", "app", fail=True)
    assert not (root / ".wick").exists()
    try:
        previous = None
        for flag in flags:
            marker.write_text(" ".join(flag))
            cli("compose", "build", *flag, "app")
            image = json.loads(cli("image", "inspect", "test/memory:dev"))[0]
            assert image["Id"] != previous
            previous = image["Id"]
            cli("compose", "build", *flag, "app")
            assert json.loads(cli("image", "inspect", "test/memory:dev"))[0]["Id"] == previous
        assert not cli("ps", "-aq").strip()
    finally:
        cli("engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(str(Path(sys.argv[1]).resolve()), Path(directory))
