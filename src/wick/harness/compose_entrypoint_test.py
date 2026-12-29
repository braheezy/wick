"""Verify one-off entrypoint overrides on a disposable managed Wick runtime."""
import json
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

    def run(*args, code=0):
        result = subprocess.run([binary, *args], cwd=home, env=env, timeout=90,
                                capture_output=True, text=True)
        assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout

    (home / "compose.yaml").write_text("""services:
  app:
    image: alpine
    entrypoint: [sh, -c]
    command: ["echo service-started; exec sleep 300"]
    stop_grace_period: 1s
""")
    stack = ("compose", "-p", "entrypoint")
    one_off = (*stack, "run", "--rm", "-T", "--no-deps")
    try:
        run(*stack, "up", "-d")
        original = run(*stack, "ps", "-q", "app").strip()
        before = set(run("ps", "-aq").splitlines())
        assert run(*one_off, "app", "echo inherited") == "inherited\n"
        assert run(*one_off, "--entrypoint", "echo 'two words'", "app") == "two words\n"
        assert run(*one_off, "--entrypoint=echo", "app", "--entrypoint") == "--entrypoint\n"
        assert run(*one_off, "--entrypoint=", "app", "echo", "cleared") == "cleared\n"
        run(*one_off, "--entrypoint=sh -c", "app", "exit 7", code=7)
        run(*one_off, "--entrypoint=echo 'unclosed", "app", code=1)
        run(*one_off, "--entrypoint=", "app", code=1)
        assert set(run("ps", "-aq").splitlines()) == before
        run(*stack, "up", "-d")
        assert run(*stack, "ps", "-q", "app").strip() == original
        state = json.loads(run("inspect", original))[0]
        assert state["State"]["Running"]
        assert state["Config"]["Entrypoint"] == ["sh", "-c"]
        assert state["Config"]["Cmd"] == ["echo service-started; exec sleep 300"]
        assert state["Path"] == "sh" and state["Args"] == ["-c", *state["Config"]["Cmd"]]
        assert run(*stack, "logs", "--no-log-prefix", "app") == "service-started\n"
        run(*stack, "down")
        assert not run("ps", "-aq").strip()
    finally:
        run("engine", "stop")
    print("Verified entrypoint inheritance, override, clearing, failure and one-off cleanup")
