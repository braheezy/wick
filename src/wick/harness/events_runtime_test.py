"""Verify Docker event replay and silent expiry in a private managed pool."""
import json
import os
import select
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from image_fixture import seed

wick, program = (Path(arg).resolve() for arg in sys.argv[1:])
with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
    home = Path(directory)
    state = home / ".wick"
    store = state / "store"
    state.mkdir(mode=0o700)
    store.mkdir(mode=0o700)
    seed(store, program)
    (state / "settings.json").write_text(json.dumps({
        "cpus": 2, "memory_gib": 2, "root_disk_gib": 1,
        "volume_disk_gib": 1, "idle_seconds": 0,
    }))
    env = dict(HOME=directory, PATH=os.environ["PATH"], TZ="UTC")
    docker_env = dict(env, DOCKER_HOST=f"unix://{state / 'docker.sock'}",
                      DOCKER_API_VERSION="1.52")

    def run(binary, *args, cli_env=env):
        result = subprocess.run([binary, *args], cwd=directory, env=cli_env,
                                capture_output=True, text=True, timeout=30)
        assert result.returncode == 0, result
        return result.stdout

    try:
        run(wick, "engine", "start")
        since = f"{time.time():.6f}"
        run(wick, "create", "--name", "event-probe", "--pull", "never", "wick-test")
        run(wick, "start", "event-probe")
        run(wick, "wait", "event-probe")
        run(wick, "rm", "event-probe")
        until = f"{time.time():.6f}"
        for binary, cli_env in ((wick, env), ("docker", docker_env)):
            rows = run(binary, "events", "--since", since, "--until", until,
                       "--filter", "container=event-probe",
                       "--format", "{{.Action}}", cli_env=cli_env)
            assert rows.splitlines() == ["create", "start", "die", "destroy"], rows
            # Cancel after receiving replay so the subscription is known to
            # have been admitted. Exceed the four-slot limit across attempts.
            for _ in range(5):
                with subprocess.Popen(
                    [binary, "events", "--since", since, "--format", "{{.Action}}"],
                    cwd=directory, env=cli_env, stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE, text=True,
                ) as stream:
                    try:
                        assert select.select([stream.stdout], [], [], 5)[0]
                        assert stream.stdout.readline().strip() == "create"
                    finally:
                        stream.terminate()
                        stream.communicate(timeout=5)
            # No further event is needed to wake the deadline timer. Repeated
            # expirations must release the four subscriber slots.
            for _ in range(5):
                start = time.monotonic()
                deadline = f"{time.time() + 0.15:.6f}"
                rows = run(binary, "system", "events", "--until", deadline,
                           "--format", "json", cli_env=cli_env)
                assert rows == "", rows
                assert 0.05 <= time.monotonic() - start < 5
    finally:
        run(wick, "engine", "stop")
print("Verified managed Docker/Wick event replay, quiet expiry and subscriber reuse")
