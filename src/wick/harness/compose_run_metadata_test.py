"""Verify named and labeled Compose one-off containers in a disposable managed VM."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = Path(home, ".docker/config.json")
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=home, env=env, timeout=90,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    (Path(home) / "app.labels").write_text("tier=file\nfile-only=present\n")
    (Path(home) / "compose.yaml").write_text("""services:
  app:
    image: busybox:1.37
    container_name: main-app
    labels: {tier: service, retained: 'yes'}
    label_file: app.labels
    depends_on: [dep]
    command: [sleep, '300']
    stop_grace_period: 1s
  dep:
    image: busybox:1.37
    labels: {tier: dependency}
    command: [sleep, '300']
    stop_grace_period: 1s
""")
    stack = ("compose", "-p", "metadata")
    one_off = (*stack, "run", "--rm", "-T")
    for args in (("--name=bad/name",), ("--name=abcdef123456",), ("--label=bare",),
                 ("--label=com.docker.compose.project=foreign",), ("--label==value",)):
        run(*one_off, *args, "app", "true", fail=True)
    assert not Path(home, ".wick").exists()

    child = None
    try:
        # The name conflicts with a dependency even when both are absent.
        run(*one_off, "--name=METADATA-dep-1", "app", "true", fail=True)
        assert not run("ps", "-aq") and not run("images", "-q")
        run(*stack, "up", "-d")
        main = run(*stack, "ps", "-q", "app")
        dep = run(*stack, "ps", "-q", "dep")
        assert main and dep
        run(*one_off, "--name=MAIN-APP", "app", "true", fail=True)
        run(*one_off, "--name=metadata-dep-1", "app", "true", fail=True)
        child = subprocess.Popen([wick, *one_off, "--name", "debug-job", "--label=tier=first",
                                  "-l", "tier=job", "--label=note=a=b", "--label=blank=", "app",
                                  "sh", "-ec", "echo ready >/tmp/index.html; busybox httpd -p 8080 -h /tmp; "
                                  "while [ ! -f /tmp/release ]; do sleep 0.1; done; echo done"],
                                 cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        for _ in range(120):
            result = subprocess.run([wick, "inspect", "debug-job"], cwd=home, env=env,
                                    capture_output=True, text=True, timeout=10)
            if result.returncode == 0:
                row = json.loads(result.stdout)[0]
                if row["State"]["Running"]:
                    break
            assert child.poll() is None, child.communicate()
            time.sleep(0.1)
        else:
            raise AssertionError("named container did not become running")
        assert row["Name"] == "/debug-job" and row["HostConfig"]["AutoRemove"]
        labels = row["Config"]["Labels"]
        assert {key: labels[key] for key in ("tier", "retained", "file-only", "note", "blank")} == {
            "tier": "job", "retained": "yes", "file-only": "present", "note": "a=b", "blank": ""}
        docker = ("docker", "-H", run("engine", "socket"))
        docker_labels = json.loads(subprocess.check_output(
            [*docker, "inspect", "-f", "{{json .Config.Labels}}", "debug-job"],
            cwd=home, env=env, text=True, timeout=10))
        assert docker_labels == labels
        assert run("ps", "-q", "--no-trunc", "--filter", "label=tier=job") == row["Id"]
        for _ in range(30):
            response = subprocess.run([wick, *stack, "exec", "-T", "dep", "wget", "-qO-", "-T", "2",
                                       "http://debug-job:8080/"], cwd=home, env=env,
                                      text=True, capture_output=True, timeout=10)
            if response.returncode == 0:
                assert response.stdout.strip() == "ready"
                break
            time.sleep(0.1)
        else:
            raise AssertionError("named container was unreachable through the project network")
        run("exec", "debug-job", "touch", "/tmp/release")
        stdout, stderr = child.communicate(timeout=20)
        assert child.returncode == 0 and stdout.strip() == "done", (stdout, stderr)
        child = None
        run("inspect", "debug-job", fail=True)
        run(*one_off, "--name=debug-job", "app", "true")
        run("inspect", "debug-job", fail=True)
        run(*stack, "up", "-d")
        assert run(*stack, "ps", "-q", "app") == main and run(*stack, "ps", "-q", "dep") == dep
        original = json.loads(run("inspect", main))[0]["Config"]["Labels"]
        assert original["tier"] == "service" and original["file-only"] == "present" and "note" not in original
        run(*stack, "down")
        assert not run("ps", "-aq")
    finally:
        if child is not None:
            if child.poll() is None:
                child.terminate()
            child.communicate(timeout=10)
        run("engine", "stop")
    print("Verified one-off name and label overrides, collisions, DNS, ownership and cleanup")
