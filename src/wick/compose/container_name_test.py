"""Native Compose names and service identity in an isolated managed engine."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile


def exercise(wick, root):
    env = dict(HOME=str(root), PATH=os.environ["PATH"], TERM="dumb",
               DOCKER_HOST=f"unix://{root}/.wick/docker.sock")
    file = root / "compose.yaml"

    def call(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=root, env=env, capture_output=True,
                                text=True, timeout=90)
        if bool(result.returncode) != fail:
            raise AssertionError((args, result.returncode, result.stdout, result.stderr))
        return result.stderr if fail else result.stdout

    def compose(*args, **kwargs):
        return call("compose", "-p", "demo", *args, **kwargs)

    def write(name):
        file.write_text(f"""services:
  api:
    image: busybox
    container_name: {name}
    command: [sh, -c, "echo ok >/tmp/index.html; exec busybox httpd -f -p 8080 -h /tmp"]
  client:
    image: busybox
    command: sleep 300
""")

    call("engine", "start")
    try:
        call("pull", "busybox")
        write("es")
        compose("up", "-d")
        identity = compose("ps", "-q", "api").strip()
        assert identity and "es\tapi\trunning" in compose("ps"), compose("ps")
        call("exec", "es", "touch", "/tmp/marker")
        for label in ("api", "es"):
            assert compose("exec", "-T", "client", "wget", "-qO-", "-T", "3", f"http://{label}:8080/").strip() == "ok"
        compose("up", "-d")
        assert "container_name" in compose("up", "-d", "--scale", "api=2", fail=True)
        compose("run", "--rm", "-T", "--no-deps", "api", "true")
        compose("stop", "-t0", "api")
        compose("start", "api")
        compose("exec", "-T", "api", "test", "-f", "/tmp/marker")
        write("DEMO-client-1")
        assert "name" in compose("up", "-d", fail=True)
        assert compose("ps", "-q", "api").strip() == identity
        write("search_2.local")
        compose("up", "-d", "-t0")
        assert compose("ps", "-q", "api").strip() != identity
        assert "search_2.local" in compose("ps"), compose("ps")
        compose("down", "-t0")
        assert not compose("ps", "-a", "-q").strip()
    finally:
        call("engine", "stop")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wick", default="/opt/homebrew/bin/wick")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(parser.parse_args().wick).resolve(), Path(directory))
    print("Compose container name checks passed")
