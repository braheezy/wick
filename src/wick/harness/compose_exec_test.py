"""Project-style Compose exec commands in a disposable Wick VM."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    (home / "Dockerfile").write_text("""FROM alpine:3.22
RUN apk add --no-cache bash curl busybox-extras
COPY entrypoint.sh /entrypoint.sh
COPY --chown=123:456 entrypoint.sh /owned
RUN touch /pid && chown 123:456 /pid && chmod 0644 /pid
USER 123:456
""")
    entry = home / "entrypoint.sh"
    entry.write_text("#!/bin/bash\necho script-ok\n")
    entry.chmod(0o755)
    (home / "compose.yaml").write_text("""
services:
  web-blue:
    image: exec-test:local
    command: ["sh", "-c", "echo healthy >/tmp/health && exec busybox-extras httpd -f -p 8080 -h /tmp"]
    stop_grace_period: 1s
""")
    stack = ("compose", "-p", "commands")
    try:
        run("build", "-t", "exec-test:local", ".")
        run(*stack, "up", "-d")
        cmd = (*stack, "exec", "-T", "web-blue")
        assert run(*cmd, "stat", "-c", "%u:%g", "/owned", "/pid", "/entrypoint.sh").splitlines() == [
            "123:456", "123:456", "0:0"]
        run(*cmd, "sh", "-ec", "echo updated >/owned; echo $$ >/pid; test ! -w /entrypoint.sh")
        assert run(*cmd, "bash", "-c", 'echo "$1"', "bash", "two words") == "two words\n"
        result = subprocess.run([binary, *cmd, "bash"], cwd=tmp, env=env, timeout=10,
                                capture_output=True, text=True, input="echo stdin-ok\n")
        assert result.returncode == 0 and result.stdout == "stdin-ok\n", result
        for flag, expected in (("--interactive=false", ""), ("-i=false", ""),
                               ("--interactive=true", "stdin-ok\n"), ("-i", "stdin-ok\n")):
            result = subprocess.run([binary, *stack, "exec", "-T", flag, "web-blue",
                                     "sh", "-c", "cat; echo stderr >&2; exit 23"],
                                    cwd=tmp, env=env, timeout=10, capture_output=True,
                                    text=True, input="stdin-ok\n")
            assert (result.returncode, result.stdout, result.stderr) == (23, expected, "stderr\n"), result
        assert run(*cmd, "curl", "-s", "http://localhost:8080/health") == "healthy\n"
        assert run(*stack, "exec", "web-blue", "/entrypoint.sh") == "script-ok\n"
        run(*stack, "down")
    except Exception:
        print(run("ps", "-a"))
        print(run(*stack, "logs", "web-blue"))
        print(run("engine", "logs")[-1200:])
        raise
    finally:
        run("engine", "stop")
