"""Docker Compose 5.8.1 foreground up and Docker socket wake in an isolated VM."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode


def replay(path, service):
    filters = {"type": {"container": True}, "label": {f"com.docker.compose.service={service}": True}}
    query = urlencode({"filters": json.dumps(filters), "since": "0"})
    request = f"GET /v1.52/events?{query} HTTP/1.1\r\nHost: localhost\r\n\r\n"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(5)
        client.connect(str(path))
        client.sendall(request.encode())
        with client.makefile("rb") as stream:
            assert stream.readline().startswith(b"HTTP/1.1 200")
            while stream.readline().strip():
                pass
            events = [json.loads(stream.readline()) for _ in range(3)]
    assert [event["Action"] for event in events] == ["create", "start", "die"], events
    for event in events:
        assert event["Actor"]["Attributes"]["name"] == f"tiny-{service}-1"
    assert events[-1]["Actor"]["Attributes"]["exitCode"] == "0"


def exercise(binary, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], COMPOSE_MENU="false")
    project = home / "project"
    project.mkdir()
    config = home / ".docker" / "config.json"
    config.parent.mkdir()
    config.write_text(json.dumps({"cliPluginsExtraDirs": ["/opt/homebrew/lib/docker/cli-plugins"]}))
    (project / "compose.yaml").write_text("""services:
  job:
    image: alpine
    command: ["sh", "-ec", "echo first; echo persisted > /data/value; sleep 1; echo last"]
    volumes:
      - saved:/data
  quick:
    image: busybox:1.37
    command: ["echo", "quick-exit"]
volumes:
  saved:
""")

    def run(*args):
        return subprocess.check_output(args, cwd=project, env=env, text=True, timeout=90)

    def wick(*args):
        return run(binary, "engine", *args)

    docker = ["docker", "--context", "wick"]
    compose = docker + ["compose", "-p", "tiny", "--progress", "plain"]
    endpoint = home / ".wick/docker.sock"

    def wait_idle():
        for _ in range(80):
            if wick("status") == "stopped\n":
                assert "Idle VM" in wick("doctor")
                assert endpoint.stat().st_ino == inode
                return
            time.sleep(0.25)
        raise RuntimeError("empty VM did not idle")

    try:
        wick("config", "--idle-seconds", "2", "--memory", "2G")
        wick("start", "--project-rw", project)
        run(binary, "docker", "setup")
        inode = endpoint.stat().st_ino
        wait_idle()
        result = subprocess.run(compose + ["up"], env=env, cwd=project, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=90)
        print(result.stdout, flush=True)
        result.check_returncode()
        for text in ("Downloading", "first", "last", "quick-exit"):
            assert text in result.stdout, text
        assert result.stdout.count("exited with code 0") == 2
        replay(endpoint, "quick")
        replay(endpoint, "job")
        time.sleep(3)
        assert wick("status") == "running\n"
        run(*compose, "down")
        wait_idle()
        with ThreadPoolExecutor(max_workers=4) as workers:
            reports = list(workers.map(lambda _: run(*docker, "ps", "-q"), range(4)))
        assert reports == [""] * 4
        assert endpoint.stat().st_ino == inode
        assert run(*docker, "run", "--rm", "-v", "tiny_saved:/data",
                   "alpine", "cat", "/data/value") == "persisted\n"
        wait_idle()
    except Exception:
        print(wick("logs")[-3000:])
        raise
    finally:
        wick("stop")
    assert not endpoint.exists()
    assert not (home / ".wick/engine.idle").exists()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("Compose foreground, repeated wake and explicit stop passed")
