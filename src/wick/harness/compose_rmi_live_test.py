"""Exercise Compose down --rmi with a signed runtime and disposable engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(binary, home):
    env = dict(PATH=os.environ["PATH"], HOME=str(home))
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=home, env=env, timeout=120,
                                capture_output=True, text=True)
        assert (result.returncode != 0) == fail, result
        return result.stdout

    stack = ("compose", "-p", "rmitest")
    (home / "compose.yaml").write_text("""services:
  built:
    build: .
    command: [sleep, '300']
    volumes: ['data:/data']
  named:
    image: alpine:3.22
    command: [sleep, '300']
volumes: {data: {}}
""")

    def identity(service):
        return json.loads(run("inspect", f"rmitest-{service}-1"))[0]["Id"]

    def prepare():
        # Seed the implicit local build tag without needing a BuildKit worker.
        run("pull", "busybox:1.37")
        run("tag", "busybox:1.37", "rmitest-built:latest")
        run(*stack, "up", "-d", "--no-build")

    try:
        prepare()
        original = identity("built"), identity("named")
        run(*stack, "up", "-d", "--no-build")
        assert original == (identity("built"), identity("named"))
        run(*stack, "up", "-d", "--no-build", "--force-recreate", "built")
        assert original[0] != identity("built") and original[1] == identity("named")
        preview = run(*stack, "down", "--dry-run", "--rmi=local", "-v")
        assert "remove image rmitest-built:latest" in preview, preview
        run("image", "inspect", "rmitest-built:latest")
        run(*stack, "down", "--rmi=local", "-v")
        assert not run("ps", "-aq").strip()
        run("image", "inspect", "rmitest-built:latest", fail=True)
        run("image", "inspect", "alpine:3.22")
        run("image", "inspect", "busybox:1.37")
        run("volume", "inspect", "rmitest_data", fail=True)

        prepare()
        run("create", "--name", "held", "alpine:3.22", "sleep", "300")
        run(*stack, "down", "--rmi=all")
        run("image", "inspect", "rmitest-built:latest", fail=True)
        run("image", "inspect", "alpine:3.22")
        run("inspect", "held")
        run("rm", "held")
        run(*stack, "down", "--rmi=all")
        run("image", "inspect", "alpine:3.22", fail=True)
        run("image", "inspect", "busybox:1.37")
        assert not run("ps", "-aq").strip()
        run("volume", "inspect", "rmitest_data")
        (home / "compose.yaml").rename(home / "saved.yaml")
        run(*stack, "down", "--volume", "--remove-orphans", "built")
        run("volume", "inspect", "rmitest_data")
        run(*stack, "down", "-v")
        run("volume", "inspect", "rmitest_data", fail=True)
    finally:
        run("engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp))
    print("Compose down --rmi retained aliases, protected occupied images and removed selected tags")
