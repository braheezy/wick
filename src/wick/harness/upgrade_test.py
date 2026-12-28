"""Exercise Homebrew keg removal on Apple Silicon with HVF and registry access."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def exercise(home, current, previous=None, broken=None, *, idle):
    previous = previous or current
    env = {"HOME": str(home), "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}

    def run(*args, cli=current, failure=None):
        result = subprocess.run([cli, *args], cwd=home, env=env, capture_output=True,
                                text=True, timeout=90)
        if failure is None:
            assert result.returncode == 0, (args, result.stderr)
        else:
            assert result.returncode != 0 and failure in result.stderr, result
        return result.stdout

    keg = home / "Cellar/wick/old"
    old = keg / "bin/wick"
    helper = keg / "libexec/wick-engine"
    for path in (old, helper):
        path.parent.mkdir(parents=True)
        shutil.copy2(previous.parent.parent / path.relative_to(keg), path)
    (keg / "share").symlink_to(previous.parent.parent / "share", target_is_directory=True)

    state = home / ".wick"
    pid = state / "wick-engine.pid"
    log = state / "wick-engine.log"
    try:
        if idle:
            run("engine", "config", "--idle-seconds", "3", cli=old)
        run("docker", "setup", cli=old)
        original = pid.read_text()
        disk = (state / "volumes.ext4").stat().st_ino
        run("run", "-d", "--name", "keep", "alpine", "sleep", "300", cli=old)
        assert "update pending" in run("engine", "doctor")
        helper.unlink()
        if broken:
            run("docker", "setup", cli=broken, failure="UnknownProcess")
        assert "update pending" in run("engine", "doctor")
        for _ in range(2):
            run("docker", "setup")
            assert pid.read_text() == original
        saved = log.rename(log.with_suffix(".saved"))
        try:
            log.touch(mode=0o600)
            run("engine", "stop", failure="could not verify")
        finally:
            saved.replace(log)
        assert run("exec", "keep", "echo", "alive") == "alive\n"
        run("rm", "-f", "keep")
        if idle:
            for _ in range(30):
                time.sleep(0.5)
                if run("engine", "status").split()[1] in ("idle", "stopped"):
                    break
            else:
                raise RuntimeError("previous engine did not shut down when idle")
            run("docker", "setup")
        else:
            run("engine", "restart")
        assert pid.read_text() != original
        assert "update pending" not in run("engine", "doctor")
        assert (state / "volumes.ext4").stat().st_ino == disk
        assert run("run", "--rm", "alpine", "echo", "ready") == "ready\n"
        run("context", "rm", "wick")
        run("context", "create", "wick", "--docker", "host=unix:///other.sock")
        run("docker", "setup", failure="points elsewhere")
        assert "unix:///other.sock" in run("context", "inspect", "wick")
    finally:
        run("engine", "stop")

    with subprocess.Popen(["/bin/sleep", "30"], start_new_session=True) as other:
        try:
            pid.write_text(str(other.pid))
            run("engine", "stop")
            assert other.poll() is None
        finally:
            other.terminate()


if __name__ == "__main__":
    binaries = [Path(arg).resolve() for arg in sys.argv[1:]]
    for idle in (False, True):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as root:
            exercise(Path(root), *binaries, idle=idle)
    print("Managed engine upgrade passed")
