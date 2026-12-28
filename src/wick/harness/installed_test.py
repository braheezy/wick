"""Apple Silicon, HVF access and network required. Never target a user socket."""
import concurrent.futures
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def exercise(binary, home):
    env = {"PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(home)}
    def run(*args, timeout=60):
        return subprocess.check_output([binary, *args], env=env, cwd=home,
                                       text=True, timeout=timeout)
    project = home / "project"
    project.mkdir()
    compose = project / "compose.yaml"
    compose.write_text('services:\n  worker:\n    image: alpine\n    command: ["sleep", "300"]\n')
    def stack(*args):
        return run("compose", "-p", "smoke", "-f", compose, *args)

    assert stack("config", "--services") == "worker\n"
    assert run("engine", "status").split()[1] == "stopped"
    assert not (home / ".wick").exists()
    agent = home / "Library/LaunchAgents/com.github.braheezy.wick.plist"
    run("engine", "autostart", "on")
    subprocess.run(["/usr/bin/plutil", "-lint", agent], check=True)
    run("engine", "autostart", "off")
    assert not agent.exists()
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda name: run("run", "--rm", "alpine", "echo", name),
                                    ("cold", "concurrent")))
        assert results == ["cold\n", "concurrent\n"]
        run("volume", "create", "smoke")
        run("run", "--rm", "-v", "smoke:/data", "alpine", "sh", "-c", "echo saved >/data/value")
        run("engine", "restart")
        assert run("run", "--rm", "-v", "smoke:/data", "alpine", "cat", "/data/value") == "saved\n"
        run("docker", "setup")
        subprocess.run(["docker", "--context", "wick", "ps"], cwd=home, env=env, check=True)
        (project / "Dockerfile").write_text("FROM alpine\nRUN echo ready >/ready\n")
        run("build", "-t", "wick-smoke:latest", project, timeout=600)
        assert run("run", "--rm", "wick-smoke:latest", "cat", "/ready") == "ready\n"
        run("engine", "config", "--cpus", "4", "--memory", "4G", "--idle-seconds", "3")
        run("engine", "restart")
        assert run("run", "--rm", "alpine", "nproc") == "4\n"
        stack("up", "-d")
        time.sleep(4)
        assert run("engine", "status").split()[1] == "running"
        assert "running" in stack("ps")
        stack("down", "-t", "1")
        for _ in range(30):
            time.sleep(0.5)
            if run("engine", "status").split()[1] in ("idle", "stopped"):
                break
        else:
            raise RuntimeError("empty engine remained active")
        assert "guest online_cpus=4 ram_mib=4096" in run("engine", "logs")
    finally:
        run("engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
        exercise(Path(sys.argv[1]).resolve(), Path(home))
    print("Installed runtime passed")
