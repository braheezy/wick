"""Watch a disposable project with real macOS events and a private Wick pool."""
import os
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    root = home / "project"
    root.mkdir()
    env = dict(HOME=tmp, PATH=tmp)
    src = root / "src"
    src.mkdir()
    folders = root / "folders"
    empty = folders / "nested/empty"
    empty.mkdir(parents=True)
    empty.chmod(0o751)
    for ignored in ("Dockerfile", "compose.override.yml", ".file.swp", "4913", "file~"):
        (folders / ignored).write_text("ignored")
    (folders / ".idea").mkdir()
    (folders / ".idea/settings").write_text("ignored")
    stamped = folders / "nested/data"
    stamped.write_text("first")
    os.utime(stamped, (1700000000, 1700000000))
    os.utime(empty.parent, (1600000000, 1600000000))
    (src / "keep.txt").write_text("first")
    (src / "ignore.txt").write_text("excluded")
    (src / "secret.txt").write_text("excluded")
    (src / "temp.bin").write_text("excluded")
    (src / "link.txt").symlink_to(src / "keep.txt")
    (root / "reload").write_text("initial")
    (root / "signal").write_text("initial")
    (root / "trigger").write_text("initial")
    (root / "version").write_text("before")
    (root / ".dockerignore").write_text("src/secret.txt\n")
    (root / "Dockerfile").write_text("FROM alpine:3.22\nCOPY version /version\n")
    (root / "compose.yaml").write_text("""
name: watching
services:
  app:
    image: watch-test:dev
    build: .
    command: [sh, -c, "echo started >> /tmp/starts && exec sleep 600"]
    stop_grace_period: 1s
    develop:
      watch:
        - action: sync
          path: src
          target: /work
          include: "**/*.txt"
          ignore: [ignore.txt]
          initial_sync: true
        - {action: sync, path: folders, target: /folders, x-initialSync: true}
        - action: sync+exec
          path: trigger
          target: /trigger
          exec:
            command: [sh, -c, 'echo "$$TOKEN:$$(cat /trigger)" > /tmp/result']
            working_dir: /
            environment: {TOKEN: ran}
        - {action: sync+restart, path: reload, target: /reload}
        - {action: restart, path: signal}
        - {action: rebuild, path: version}
""")

    def cli(*args):
        r = subprocess.run([wick, *args], cwd=root, env=env, text=True, capture_output=True,
                           timeout=90)
        assert r.returncode == 0, (args, r.stdout, r.stderr)
        return r.stdout

    def read(path, replica=1):
        return cli("compose", "exec", "-T", "--index", str(replica), "app", "cat", path).strip()

    def wait_for(marker, start=0):
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            data = log.read_text()[start:]
            if marker in data:
                return
            if proc.poll() is not None or "wick compose watch:" in data:
                break
            time.sleep(.08)
        raise AssertionError((marker, log.read_text()))

    def edit(action, changes):
        start = len(log.read_text())
        changes()
        wait_for(action + " app", start)

    def watch(*args):
        with log.open("w") as output:
            return subprocess.Popen([wick, "compose", *args], cwd=root, env=env, stdout=output,
                                    stderr=subprocess.STDOUT)

    def stop():
        if proc.poll() is None:
            proc.terminate()
        proc.wait(timeout=10)

    log = home / "watch.log"
    assert "sync+exec" in cli("compose", "watch", "--dry-run")
    assert not (home / ".wick").exists()
    # Refuse a symlink source and an unsupported hook before starting a VM.
    for rule in ("action: sync, path: src/link.txt, target: /app",
                 "action: sync, path: src, target: /app/../outside",
                 "action: sync+exec, path: src, target: /app, exec: {command: echo, privileged: true}"):
        (root / "invalid.yaml").write_text(
            "services: {app: {image: alpine, develop: {watch: [{" + rule + "}]}}}")
        bad = subprocess.run([wick, "compose", "-f", "invalid.yaml", "watch"],
                             cwd=root, env=env, capture_output=True, timeout=5)
        assert bad.returncode == 1 and not (home / ".wick").exists(), bad
    proc = watch("up", "--build", "--watch")
    try:
        wait_for("Watch enabled")
        assert read("/work/keep.txt") == "first"
        assert cli("compose", "exec", "-T", "app", "ls", "/work").strip() == "keep.txt"
        old = cli("compose", "ps", "-q", "app")
        def guest(*args):
            return cli("compose", "exec", "-T", "app", *args).strip()

        assert guest("ls", "-A", "/folders") == "nested"
        edit("sync", lambda: (folders / "Dockerfile").write_text("changed"))
        assert read("/folders/Dockerfile") == "changed"
        path = "/folders/nested/empty"
        assert guest("stat", "-c", "%Y", "/folders/nested/data") == "1700000000"
        assert guest("stat", "-c", "%Y", "/folders/nested") == "1600000000"
        edit("sync", lambda: stamped.write_text("second"))
        assert read("/folders/nested/data") == "second"
        assert guest("stat", "-c", "%Y", "/folders/nested") == "1600000000"
        edit("sync", stamped.unlink)
        # Larger than one pool archive, with a partial final transfer frame.
        large = folders / "large"
        with (root / "source").open("wb") as stream:
            stream.seek(17 * 1024 * 1024)
            stream.write(b"tail")
        edit("sync", lambda: (root / "source").rename(large))
        assert guest("stat", "-c", "%s", "/folders/large") == str(17 * 1024 * 1024 + 4)
        assert guest("tail", "-c", "4", "/folders/large") == "tail"
        edit("sync", large.unlink)
        assert guest("stat", "-c", "%a", path) == "751"
        edit("sync", lambda: empty.chmod(0o700))
        assert guest("stat", "-c", "%a", path) == "700"
        guest("touch", "/folders/nested/guest")
        edit("sync", empty.rmdir)
        assert guest("ls", "/folders/nested") == "guest"
        edit("sync", lambda: empty.write_text("replacement"))
        assert read(path) == "replacement"
        edit("sync", lambda: (empty.unlink(), empty.mkdir()))
        assert guest("stat", "-c", "%F", path) == "directory"
        edit("sync", lambda: (empty.rmdir(), empty.parent.rmdir()))
        assert guest("ls", "/folders/nested") == "guest"
        (src / "new").mkdir()
        edit("sync", lambda: (src / "new/file.txt").write_text("data"))
        assert read("/work/new/file.txt") == "data"
        edit("sync", lambda: (src / "new/file.txt").rename(src / "keep.txt"))
        assert read("/work/keep.txt") == "data"
        assert not cli("compose", "exec", "-T", "app", "ls", "/work/new").strip()
        edit("sync+exec", lambda: (root / "trigger").write_text("edited"))
        assert read("/tmp/result") == "ran:edited"
        edit("sync+restart", lambda: (root / "reload").write_text("updated"))
        assert read("/reload") == "updated"
        assert read("/tmp/starts").count("started") == 2
        edit("restart", lambda: (root / "signal").write_text("restart"))
        assert read("/tmp/starts").count("started") == 3
        assert old == cli("compose", "ps", "-q", "app")
        edit("rebuild", lambda: (root / "version").write_text("after"))
        assert read("/version") == "after"
        assert old != cli("compose", "ps", "-q", "app")
        assert read("/work/keep.txt") == "data"
        proc.send_signal(signal.SIGINT)
        assert proc.wait(timeout=15) == 0
        assert not cli("compose", "ps", "-q")
        cli("compose", "up", "-d", "--scale", "app=2")
        proc = watch("watch", "--no-up", "app")
        wait_for("Watch enabled")
        assert read("/work/keep.txt") == "data"
        assert read("/work/keep.txt", 2) == "data"
        edit("sync", lambda: (src / "keep.txt").write_text("scaled"))
        assert read("/work/keep.txt") == read("/work/keep.txt", 2) == "scaled"
        edit("sync", lambda: (src / "keep.txt").unlink())
        assert not cli("compose", "exec", "-T", "app", "ls", "/work").strip()
        stop()
        assert proc.returncode == 0
        assert len(cli("compose", "ps", "-q").splitlines()) == 2
        cli("compose", "down")
        proc = watch("watch", "--quiet", "--prune=false", "app")
        wait_for("Watch enabled")
        edit("sync", lambda: (src / "new.txt").write_text("fresh"))
        assert read("/work/new.txt") == "fresh"
        stop()
        assert proc.returncode == 0
        assert len(cli("compose", "ps", "-q").splitlines()) == 1
        print("Verified all five actions, filtering, rename, deletion, SIGINT and scaled reattachment")
    except Exception:
        print(log.read_text()[-1000:])
        print(cli("compose", "logs", "app"))
        raise
    finally:
        stop()
        cli("engine", "stop")
