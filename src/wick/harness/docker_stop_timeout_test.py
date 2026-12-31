"""Check container stop timeout policy with both clients on a private managed pool."""
import json
import os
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
    env = dict(HOME=directory, PATH=os.environ["PATH"])
    docker_env = dict(env, DOCKER_HOST=f"unix://{state / 'docker.sock'}",
                      DOCKER_API_VERSION="1.52")

    def run(binary, *args, cli_env=env, fail=False):
        result = subprocess.run([binary, *args], cwd=directory, env=cli_env,
                                capture_output=True, text=True, timeout=30)
        assert (result.returncode != 0) == fail, result
        return result.stdout.strip()

    def exercise(binary, cli_env):
        def cli(*args, fail=False):
            return run(binary, *args, cli_env=cli_env, fail=fail)

        def inspect(name):
            return json.loads(cli("inspect", name))[0]

        def ready(name, count=1):
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if cli("logs", name).splitlines().count("ready") >= count:
                    return
                time.sleep(0.05)
            raise AssertionError(inspect(name))

        def timed(low, high, *args):
            start = time.monotonic()
            cli(*args)
            elapsed = time.monotonic() - start
            assert low <= elapsed < high, (args, elapsed)

        for bad in ("-1", "31"):
            cli("create", "--name", "bounded", "--stop-timeout", bad,
                "wick-test", "stop-timeout", fail=True)
        assert not cli("ps", "-aq")

        omitted = cli("create", "wick-test", "bind-prime")
        assert inspect(omitted)["Config"].get("StopTimeout") is None
        cli("rm", omitted)

        cli("container", "create", "--name", "bounded", "--stop-timeout=31", "--stop-timeout=2",
            "wick-test", "stop-timeout")
        assert inspect("bounded")["Config"]["StopTimeout"] == 2
        # A created container can be restarted directly. Starting a running
        # container again is idempotent.
        cli("restart", "bounded")
        ready("bounded")
        assert cli("start", "bounded") == "bounded"
        timed(1.7, 6, "container", "restart", "bounded")
        ready("bounded", 2)
        timed(0, 1.5, "restart", "--time", "0", "bounded")
        ready("bounded", 3)
        assert inspect("bounded")["Config"]["StopTimeout"] == 2
        timed(1.7, 6, "container", "stop", "bounded")
        row = inspect("bounded")
        assert row["State"]["ExitCode"] == 137 and row["Config"]["StopTimeout"] == 2
        assert cli("stop", "bounded") == "bounded"
        # Restart an exited root, then deliver the graceful signal as a
        # one-shot override. The stored timeout and signal remain intact.
        cli("restart", "bounded")
        ready("bounded", 4)
        timed(0, 1.5, "stop", "--signal", "USR1", "bounded")
        row = inspect("bounded")
        assert row["State"]["ExitCode"] == 0 and row["Config"]["StopTimeout"] == 2
        assert row["Config"].get("StopSignal", "") in ("", "SIGTERM")
        cli("rm", "bounded")

        for timeout, signal, code in ((0, "SIGTERM", 137), (2, "SIGUSR1", 0)):
            name = cli("container", "run", "-d", "--stop-timeout", str(timeout),
                       "--stop-signal", signal, "wick-test", "stop-timeout")
            ready(name)
            config = inspect(name)["Config"]
            assert config["StopTimeout"] == timeout and config["StopSignal"] == signal
            timed(0, 1.5, "stop", name)
            assert inspect(name)["State"]["ExitCode"] == code
            cli("rm", name)

        assert not cli("ps", "-aq")

        if binary == wick:
            # Native disposable runs use a different create path. Inspect a
            # real attached process before stopping and automatic removal.
            with subprocess.Popen(
                [wick, "run", "--rm", "--stop-timeout=2", "wick-test", "stop-timeout"],
                cwd=directory, env=cli_env, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True,
            ) as attached:
                try:
                    # The optimized client buffers attachment output until
                    # exit. Observe the running container through the engine.
                    deadline = time.monotonic() + 10
                    name = ""
                    while time.monotonic() < deadline and attached.poll() is None:
                        name = cli("ps", "-q")
                        if name:
                            break
                        time.sleep(0.05)
                    assert name, f"attached process exited: {attached.poll()}"
                    ready(name)
                    assert inspect(name)["Config"]["StopTimeout"] == 2
                    timed(1.7, 6, "stop", name)
                    output, error = attached.communicate(timeout=10)
                    assert attached.returncode == 137 and output.strip() == "ready", (output, error)
                    assert not cli("ps", "-aq")
                finally:
                    if attached.poll() is None:
                        attached.kill()
                        attached.wait(timeout=5)
            # The managed grace budget exceeds the default client's RPC
            # timeout. Verify a real deadline across that boundary.
            name = cli("run", "-d", "--stop-timeout=21", "wick-test", "stop-timeout")
            ready(name)
            timed(20.5, 28, "stop", name)
            assert inspect(name)["State"]["ExitCode"] == 137
            cli("rm", name)

    try:
        run(wick, "engine", "start")
        exercise(wick, env)
        exercise("docker", docker_env)
    finally:
        run(wick, "engine", "stop")
print("Verified Docker/Wick stop defaults, overrides, escalation and restart lifecycle")
