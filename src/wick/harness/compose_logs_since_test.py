"""Check inclusive Compose log cutoffs on a disposable Wick engine."""
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time


def exercise(binary, home):
    env = dict(PATH=os.environ["PATH"], HOME=str(home))
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    stack = [binary, "compose", "-p", "sincecheck"]
    (home / "compose.yaml").write_text("""services:
  app:
    image: busybox:1.37
    command:
      - sh
      - -ec
      - |
        echo before
        until test -e /tmp/go; do sleep 0.05; done
        echo after
        until test -e /tmp/end; do sleep 0.05; done
        echo final >&2
""")

    def run(*args):
        result = subprocess.run(args, cwd=home, env=env, timeout=120,
                                capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError((args, result.stdout, result.stderr))
        return result.stdout

    def replay(marker):
        for _ in range(50):
            output = run(*stack, "logs", "-t", "--no-log-prefix", "app")
            if output.endswith(marker + "\n"):
                return output
            time.sleep(0.05)
        raise AssertionError(output)

    try:
        run(*stack, "up", "-d")
        replay("before")
        boundary = time.time_ns()
        run(*stack, "exec", "-T", "app", "touch", "/tmp/go")
        timed = replay("after")
        stamp = timed.splitlines()[-1].split()[0]
        unix = f"{boundary // 10**9}.{boundary % 10**9:09d}"
        assert run(*stack, "logs", "app", "--tail=2", "--index=1", "--since", unix) == "app-1 | after\n"
        assert run(*stack, "logs", "--since=1h", "--no-log-prefix") == "before\nafter\n"
        assert run(*stack, "logs", "--since=2100-01-01T00:00:00Z") == ""
        args = [*stack, "logs", "-f", "--no-log-prefix", f"--since={stamp}", "app"]
        with subprocess.Popen(args, cwd=home, env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                assert select.select([child.stdout], [], [], 10)[0], "missing replay"
                assert child.stdout.readline() == "after\n"
                run(*stack, "exec", "-T", "app", "touch", "/tmp/end")
                streams = child.communicate(timeout=10)
                assert child.returncode == 0 and streams == ("", "final\n"), streams
            finally:
                if child.poll() is None:
                    child.kill()
        run(*stack, "down")
    finally:
        run(binary, "engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp))
