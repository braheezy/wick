"""Verify Compose lint on a disposable Wick engine and BuildKit worker."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def run(wick, root, offline):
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
  linked:
    build:
      context: .
      additional_contexts: {foundation: "service:clean"}
      dockerfile_inline: |
        FROM foundation
        COPY --from=foundation /a /b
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
    targets = json.loads(compose("build", "--check", "--print", "linked"))["target"]
    assert len(targets) == 2 and all(t["call"] == "lint" for t in targets.values())
    assert all("output" not in t for t in targets.values())
    consumer = next(t for t in targets.values() if "contexts" in t)
    link = consumer["contexts"]["foundation"]
    assert link.startswith("target:") and link[7:] in targets
    original = config.read_text()
    config.write_text(original.replace("service:clean", "service:linked"))
    compose("build", "--check", "--print", "linked", fail=True)
    config.write_text(original)
    assert not (root / ".wick").exists()
    if offline:
        return

    try:
        before = images()
        assert "no warnings found" in compose("build", "--check", "clean")
        assert compose("build", "--check", "linked").count("no warnings found") == 2
        assert "FromAsCasing" in compose("build", "--check", "warning", fail=True)
        assert "unknown instruction" in compose("build", "--check", "invalid", fail=True).lower()
        combined = compose("build", "--check", "clean", "warning", "invalid", fail=True)
        assert compose("build", "--check", "linked").count("no warnings found") == 2
        assert "FromAsCasing" in combined and "unknown instruction" in combined.lower()
        assert images() == before
        compose("build", "--check=false", "warning")
        assert images() != before
    finally:
        subprocess.run([wick, "engine", "stop"], env=env, check=True, timeout=120)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=lambda value: str(Path(value).resolve()))
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(args.wick, Path(directory), args.offline)
