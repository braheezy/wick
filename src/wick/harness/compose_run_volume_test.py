"""Exercise Compose one-off mounts in a disposable managed engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    project = home / "project"
    project.mkdir()
    (home / "source").mkdir()
    proof = home / "source/proof"
    proof.write_text("host data\n")
    (project / "compose.yaml").write_text("""services:
  app:
    image: busybox:1.37
    command: [sleep, '300']
    volumes: [data:/replace, retained:/keep]
    depends_on: [dep]
  reader:
    image: busybox:1.37
    profiles: [probe]
    volumes:
      - type: volume
        source: data
        target: /view
        read_only: true
        volume: {subpath: logs/app, nocopy: true}
  dep:
    image: busybox:1.37
    command: [sleep, '300']
    volumes: [data:/data]
volumes: {data: {}, retained: {}, extra: {}}
""")
    stack = ("compose", "-f", str(project / "compose.yaml"), "-p", "mountprobe")
    job = (*stack, "run", "--rm", "-T", "--name", "mount-job")

    def run(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=home, env=env, timeout=120,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    def inspect(name):
        return json.loads(run("inspect", name))[0]

    for value in ("bad:/data:shared", "bad:relative", ":/data", "bad:/../data"):
        run(*job, "-v", value, "app", "true", fail=True)
    assert not (home / ".wick").exists()
    try:
        run(*stack, "up", "-d")
        app = inspect("mountprobe-app-1")
        dep = inspect("mountprobe-dep-1")
        run(*stack, "exec", "-T", "app", "sh", "-ec", "echo original >/replace/proof; echo keep >/keep/proof")
        run(*stack, "exec", "-T", "app", "sh", "-ec",
            "mkdir -p /replace/logs/app; echo inside >/replace/logs/app/proof")
        run(*job, "reader", "sh", "-ec", "grep -qx inside /view/proof; ! touch /view/denied")
        run(*stack, "exec", "-T", "app", "sh", "-ec",
            "mv /replace/logs /replace/saved; ln -s saved /replace/logs")
        run(*job, "reader", "true", fail=True)
        run(*stack, "exec", "-T", "app", "rm", "/replace/logs")
        run(*job, "reader", "true", fail=True)
        run(*job, "-vdata:/replace", "--volume=run-data:/replace", "-v", "./source:/host:rw,ro",
            "--volume", "/scratch", "-v", "extra:/extra", "app", "sh", "-ec",
            "test ! -e /replace/proof; echo job >/replace/proof; grep -q keep /keep/proof; "
            "grep -q 'host data' /host/proof; ! touch /host/denied; "
            "touch /scratch/proof; echo extra >/extra/proof")
        assert proof.read_text() == "host data\n" and not (home / "source/denied").exists()
        run("inspect", "mount-job", fail=True)
        run(*job, "-v", "run-data:/replace:ro", "-v", "/scratch", "-vextra:/extra", "app", "sh", "-ec",
            "grep -q job /replace/proof; ! touch /replace/denied; test ! -e /scratch/proof; grep -q extra /extra/proof")
        assert "original" == run(*stack, "exec", "-T", "app", "cat", "/replace/proof")
        assert "original" == run(*stack, "exec", "-T", "dep", "cat", "/data/proof")
        assert run(*job, "app", "echo", "--volume", "guest") == "--volume guest"
        run(*stack, "up", "-d")
        assert inspect("mountprobe-app-1")["Id"] == app["Id"]
        assert inspect("mountprobe-dep-1")["Id"] == dep["Id"]
        names = run("volume", "ls", "-q").splitlines()
        assert "run-data" in names and "mountprobe_extra" in names
        assert not any(name.startswith("anon") for name in names)
        run(*stack, "down", "-v")
        run("volume", "inspect", "run-data")
        run("volume", "rm", "run-data", "mountprobe_extra")
    finally:
        run("engine", "stop")
    print("Verified Compose run volume replacement, persistence, bind protection and cleanup")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp))
