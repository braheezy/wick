"""Exercise Compose's final readiness deadline in a disposable Wick home."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])

    def run(*args, check=True, timeout=120):
        result = subprocess.run([binary, *args], cwd=home, env=env, text=True,
                                capture_output=True, timeout=timeout)
        if check and result.returncode:
            raise AssertionError((args, result.returncode, result.stdout, result.stderr))
        return result

    def stack(*args, **kwargs):
        return run("compose", "-p", "waitbudget", *args, **kwargs)

    config = Path(home, "compose.yaml")
    config.write_text("""services:
  ready:
    image: alpine
    command: ["sleep", "300"]
    stop_grace_period: 1s
  slow:
    image: alpine
    command: ["sleep", "300"]
    stop_grace_period: 1s
    healthcheck:
      test: ["CMD", "test", "-f", "/tmp/ready"]
      interval: 1s
      timeout: 1s
      retries: 100
""")
    try:
        run("pull", "alpine")
        # Start separately so the measured interval excludes engine and image startup.
        stack("up", "-d", "--wait-timeout=1")
        original = stack("ps", "-q", "slow").stdout.strip()
        assert original
        start = time.monotonic()
        result = stack("up", "--wait", "--wait-timeout=3", check=False, timeout=15)
        elapsed = time.monotonic() - start
        assert result.returncode != 0, result.stdout
        assert "readiness timeout" in (result.stderr + result.stdout).lower(), result.stderr
        assert 2.5 <= elapsed < 7, elapsed
        assert stack("ps", "-q", "slow").stdout.strip() == original
        assert run("inspect", "-f", "{{.State.Running}}", original).stdout.strip() == "true"
        stack("exec", "-T", "slow", "touch", "/tmp/ready")
        stack("up", "--wait", "--wait-timeout", "10")
        assert stack("ps", "-q", "slow").stdout.strip() == original
        assert run("inspect", "-f", "{{.State.Health.Status}}", original).stdout.strip() == "healthy"
        for seconds in ("0", "-1"):
            stack("up", "--wait", f"--wait-timeout={seconds}")
            assert stack("ps", "-q", "slow").stdout.strip() == original
        # A new unhealthy replacement also remains available when the deadline expires.
        result = stack("up", "--force-recreate", "--wait", "--wait-timeout=1",
                       "slow", check=False, timeout=30)
        assert result.returncode != 0
        assert "readiness timeout" in (result.stderr + result.stdout).lower(), result.stderr
        replacement = stack("ps", "-q", "slow").stdout.strip()
        assert replacement and replacement != original
        assert run("inspect", "-f", "{{.State.Running}}", replacement).stdout.strip() == "true"
        stack("down")
        assert not stack("ps", "-a", "-q").stdout.strip()
    finally:
        run("engine", "stop")
