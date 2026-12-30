"""Verify Compose lint on a disposable Wick engine and BuildKit worker."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def run(wick, root):
    env = dict(PATH=os.environ["PATH"], HOME=str(root))
    project = root / "project"
    project.mkdir()
    config = project / "compose.yaml"
    config.write_text("""name: check-probe
services:
  clean:
    build:
      context: .
      dockerfile_inline: |
        FROM scratch
        RUN false
  warning:
    build:
      context: .
      dockerfile_inline: |
        FROM scratch as stage
        COPY marker /marker
  invalid:
    build:
      context: .
      dockerfile_inline: |
        FROM scratch
        INVALID instruction
""")
    (project / "marker").write_text("marker")

    def compose(*args, fail=False):
        result = subprocess.run([wick, "compose", "-f", str(config), *args],
                                env=env, capture_output=True, text=True, timeout=120)
        assert (result.returncode != 0) == fail, result
        return result.stdout + result.stderr

    def images():
        return subprocess.check_output([wick, "image", "ls", "-q"], env=env, text=True)

    preview = json.loads(compose("build", "--check", "--print", "clean"))
    assert len(preview["target"]) == 1
    assert next(iter(preview["target"].values()))["call"] == "lint"
    compose("--dry-run", "build", "--check", "clean")
    assert not (root / ".wick").exists()

    try:
        before = images()
        assert "no warnings found" in compose("build", "--check", "clean")
        assert "FromAsCasing" in compose("build", "--check", "warning", fail=True)
        assert "unknown instruction" in compose("build", "--check", "invalid", fail=True).lower()
        combined = compose("build", "--check", "clean", "warning", "invalid", fail=True)
        assert "FromAsCasing" in combined and "unknown instruction" in combined.lower()
        assert images() == before
        compose("build", "--check=false", "warning")
        assert images() != before
    finally:
        subprocess.run([wick, "engine", "stop"], env=env, check=True, timeout=120)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=lambda value: str(Path(value).resolve()))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(args.wick, Path(directory))
