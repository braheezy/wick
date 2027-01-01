"""Verify Docker health options and image inheritance on a disposable Wick VM."""
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
archive = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else None
with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
    home = Path(directory)
    state = home / ".wick"
    state.mkdir(mode=0o700)
    (state / "settings.json").write_text(json.dumps({
        "cpus": 2, "memory_gib": 2, "root_disk_gib": 2,
        "volume_disk_gib": 1, "idle_seconds": 0,
    }))
    env = dict(HOME=directory, PATH=os.environ["PATH"], TZ="UTC")
    docker_env = dict(env, DOCKER_HOST=f"unix://{state / 'docker.sock'}",
                      DOCKER_API_VERSION="1.52")

    def run(binary, *args, cli_env=env, fail=False):
        result = subprocess.run([binary, *args], cwd=directory, env=cli_env,
                                capture_output=True, text=True, timeout=60)
        assert (result.returncode != 0) == fail, result
        return result.stdout.strip()

    tag = "health-fixture:local"
    inherited = {"Test": ["CMD-SHELL", "exit 0"], "Interval": 100_000_000,
                 "Timeout": 350_000_000, "StartPeriod": 200_000_000,
                 "StartInterval": 50_000_000, "Retries": 2}

    def seed_health_image():
        saved = subprocess.check_output(["docker", "save", "alpine"],
                                        env=docker_env, timeout=30)
        output = io.BytesIO()
        with tarfile.open(fileobj=io.BytesIO(saved)) as source, tarfile.open(
                fileobj=output, mode="w", format=tarfile.USTAR_FORMAT) as target:
            record, = json.load(source.extractfile("manifest.json"))
            config = json.load(source.extractfile(record["Config"]))
            config["config"]["Healthcheck"] = inherited
            record.update(Config="config.json", RepoTags=[tag])
            for name, data in (("manifest.json", json.dumps([record]).encode()),
                               ("config.json", json.dumps(config).encode())):
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                target.addfile(entry, io.BytesIO(data))
            for layer in record["Layers"]:
                target.addfile(source.getmember(layer), source.extractfile(layer))
        subprocess.run(["docker", "load"], env=docker_env, input=output.getvalue(),
                       capture_output=True, check=True, timeout=30)

    def exercise(binary, cli_env):
        def cli(*args, fail=False):
            return run(binary, *args, cli_env=cli_env, fail=fail)

        def inspect(name):
            return json.loads(cli("inspect", name))[0]

        def wait(name, status):
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                row = inspect(name)
                health = row["State"].get("Health")
                if health and health["Status"] == status:
                    return health
                time.sleep(0.05)
            raise AssertionError(row)

        for flags in (["--health-interval=1ns"], ["--health-timeout=25h"],
                      ["--health-retries=65536"], ["--health-retries=-1"],
                      ["--no-healthcheck", "--health-cmd=exit 0"]):
            cli("create", "--name", "health-probe", *flags, "alpine", "true", fail=True)
        assert not cli("ps", "-aq")

        since = f"{time.time():.6f}"
        health = ["--health-cmd", "test -f /tmp/ready", "--health-interval", "100ms",
                  "--health-timeout", ".5s", "--health-retries", "2",
                  "--health-start-period", "2s", "--health-start-interval", "50ms"]
        cli("container", "create", "--name", "health-probe", "--network", "none",
            *health, "alpine", "sleep", "120")
        config = inspect("health-probe")["Config"]["Healthcheck"]
        assert config == {
            "Test": ["CMD-SHELL", "test -f /tmp/ready"], "Interval": 100_000_000,
            "Timeout": 500_000_000, "Retries": 2, "StartPeriod": 2_000_000_000,
            "StartInterval": 50_000_000,
        }, config
        cli("start", "health-probe")
        time.sleep(0.25)
        starting = inspect("health-probe")["State"]["Health"]
        assert starting == {"Status": "starting", "FailingStreak": 0}, starting
        cli("exec", "health-probe", "touch", "/tmp/ready")
        assert wait("health-probe", "healthy")["FailingStreak"] == 0
        cli("exec", "health-probe", "rm", "/tmp/ready")
        assert wait("health-probe", "unhealthy")["FailingStreak"] >= 2
        cli("exec", "health-probe", "touch", "/tmp/ready")
        assert wait("health-probe", "healthy")["FailingStreak"] == 0
        cli("restart", "-t", "0", "health-probe")
        assert wait("health-probe", "healthy")["FailingStreak"] == 0
        actions = cli("events", "--since", since, "--until", f"{time.time():.6f}",
                      "--filter", "container=health-probe",
                      "--filter", "event=health_status", "--format", "{{.Action}}")
        assert actions.splitlines()[:3] == [
            "health_status: healthy", "health_status: unhealthy", "health_status: healthy",
        ], actions
        cli("rm", "-f", "health-probe")

        for options, expected, status in (
            (["--health-retries=4", "--health-timeout=500ms"],
             dict(inherited, Retries=4, Timeout=500_000_000), "healthy"),
            (["--no-healthcheck=false"], inherited, "healthy"),
            (["--no-healthcheck"], dict(inherited, Test=["NONE"]), None),
            (["--health-cmd=exit 3"], dict(inherited, Test=["CMD-SHELL", "exit 3"]),
             "unhealthy"),
        ):
            name = cli("container", "run", "-d", "--network", "none", *options,
                       tag, "sleep", "120")
            result = inspect(name)
            assert result["Config"]["Healthcheck"] == expected, result
            if status is None:
                assert not result["State"].get("Health"), result
            else:
                wait(name, status)
            cli("rm", "-f", name)

        name = cli("run", "-d", "--health-interval=100ms", "alpine", "sleep", "120")
        result = inspect(name)
        assert result["Config"]["Healthcheck"]["Interval"] == 100_000_000
        assert not result["Config"]["Healthcheck"].get("Test")
        assert not result["State"].get("Health")
        cli("rm", "-f", name)

        start = time.monotonic()
        name = cli("run", "-d", "--network", "none", "--health-cmd=sleep 30",
                   "--health-interval=100ms", "--health-timeout=100ms",
                   "--health-retries=1", "alpine", "sleep", "120")
        assert wait(name, "unhealthy")["FailingStreak"] >= 1
        assert time.monotonic() - start < 8
        cli("rm", "-f", name)

        name = cli("run", "-d", "--network", "none",
                   "--health-cmd=touch /tmp/probing; sleep 30",
                   "--health-interval=100ms", "--health-timeout=10s",
                   "alpine", "sleep", "120")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if "probing" in cli("exec", name, "ls", "/tmp"):
                break
            time.sleep(0.05)
        else:
            raise AssertionError(inspect(name))
        start = time.monotonic()
        cli("stop", "-t", "0", name)
        assert time.monotonic() - start < 5
        cli("rm", name)
        assert not cli("ps", "-aq")

        if binary == wick:
            # The optimized disposable foreground path also needs to send
            # health metadata. Inspect while its attachment is still open.
            with subprocess.Popen(
                [wick, "run", "--rm", "--health-cmd=exit 0",
                 "--health-interval=100ms", "alpine", "sleep", "120"],
                cwd=directory, env=cli_env, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True,
            ) as attached:
                try:
                    deadline = time.monotonic() + 10
                    name = ""
                    while time.monotonic() < deadline and attached.poll() is None:
                        name = cli("ps", "-q")
                        if name:
                            break
                        time.sleep(0.05)
                    assert name, f"attached process exited: {attached.poll()}"
                    assert wait(name, "healthy")["FailingStreak"] == 0
                    assert inspect(name)["Config"]["Healthcheck"]["Interval"] == 100_000_000
                    cli("stop", "-t", "0", name)
                    _, error = attached.communicate(timeout=10)
                    assert attached.returncode == 137, error
                    assert not cli("ps", "-aq")
                finally:
                    if attached.poll() is None:
                        attached.kill()
                        attached.wait(timeout=5)

    try:
        run(wick, "engine", "start")
        if archive:
            run(wick, "load", "-i", archive)
        else:
            run(wick, "pull", "alpine")
        seed_health_image()
        exercise(wick, env)
        exercise("docker", docker_env)
    finally:
        run(wick, "engine", "stop")
print("Verified Docker/Wick health options, inheritance, disable, timeout and recovery")
