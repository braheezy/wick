"""Check container rm -v against a disposable managed engine and volume disk."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"],
               DOCKER_HOST=f"unix://{home}/.wick/docker.sock")
    project = home / "compose.yaml"
    project.write_text("""services:
  web:
    image: alpine
    command: sleep 300
    volumes: [/private, /shared, data:/named]
  stopped:
    image: alpine
    command: sleep 300
    volumes: [/cache]
  retained:
    image: alpine
    command: sleep 300
    volumes: [/cache]
volumes:
  data: {}
""")

    def run(*args, client=wick, fail=False):
        result = subprocess.run([client, *args], cwd=home, env=env,
                                capture_output=True, text=True, timeout=120)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    def mounts(container):
        return {item["Destination"]: item["Name"]
                for item in json.loads(run("inspect", container))[0]["Mounts"]}

    def volumes():
        return set(run("volume", "ls", "-q").splitlines())

    try:
        run("engine", "start")
        run("compose", "-p", "rmprobe", "up", "-d")
        web = "rmprobe-web-1"
        stopped = "rmprobe-stopped-1"
        retained = "rmprobe-retained-1"
        private, shared, named = (mounts(web)[path] for path in ("/private", "/shared", "/named"))
        stopped_volume = mounts(stopped)["/cache"]
        retained_volume = mounts(retained)["/cache"]
        run("exec", web, "sh", "-ec", "echo shared >/shared/proof; echo named >/named/proof")
        run("create", "--name", "peer", "-v", f"{shared}:/data", "alpine", "true")
        before = volumes()
        run("container", "rm", "--volumes", web, client="docker", fail=True)
        run("container", "rm", "--force", "--link", "--volumes", web, fail=True)
        assert volumes() == before
        run("inspect", web)
        run("rm", "-fv", web)
        assert volumes() == before - {private}
        run("inspect", web, fail=True)
        run("start", "peer")
        run("wait", "peer")
        run("rm", "peer")
        assert shared in volumes()
        run("stop", "-t", "0", stopped, retained)
        run("container", "rm", "--volumes", stopped, client="docker")
        run("container", "rm", "--volumes=false", retained)
        assert stopped_volume not in volumes() and retained_volume in volumes()
        assert named in volumes()
        assert run("run", "--rm", "-v", f"{named}:/data", "alpine", "cat", "/data/proof") == "named"
        assert run("run", "--rm", "-v", f"{shared}:/data", "alpine", "cat", "/data/proof") == "shared"
    finally:
        run("engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("Verified Docker container removal and anonymous volume retention")
