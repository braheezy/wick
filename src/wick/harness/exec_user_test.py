"""Verify per-command identity and restrictions on a disposable managed VM."""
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

    def ids(*args):
        return run(*args, "sh", "-c", "id -u; id -g").splitlines()

    try:
        run("run", "-d", "--name", "app", "--user", "123:456", "alpine", "sleep", "120")
        assert ids("exec", "app") == ["123", "456"]
        assert ids("exec", "-u", "root", "app") == ["0", "0"]
        assert run("exec", "-u", "root", "app", "id", "-u").strip() == "0"
        run("create", "-u", "root", "alpine", "true", fail=True)
        assert ids("exec", "--user", "0:234", "app") == ["0", "234"]
        assert ids("exec", "-u", "234:345", "app") == ["234", "345"]
        assert ids("exec", "-u", "nobody", "app") == ["65534", "65534"]
        status = run("exec", "-u", "root", "app", "cat", "/proc/self/status")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        for name in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"):
            assert int(fields[name], 16) == 0, (name, fields[name])
        assert fields["NoNewPrivs"].strip() == "1"
        assert fields["Seccomp"].strip() == "2"
        assert not fields["Groups"].strip()
        run("exec", "-u", "root", "app", "sh", "-c", "umask 077; echo private >/tmp/owned")
        run("exec", "app", "cat", "/tmp/owned", fail=True)
        for bad in ("1:2:3", "missing-user", "root:missing-group"):
            run("exec", "-u", bad, "app", "id", fail=True)
        assert ids("exec", "app") == ["123", "456"]
        run("stop", "-t", "1", "app")
        run("start", "app")
        assert ids("exec", "-u", "nobody", "app") == ["65534", "65534"]
        assert ids("exec", "app") == ["123", "456"]
        (home / "compose.yaml").write_text("""
services:
  web:
    image: alpine
    command: ["sleep", "120"]
    user: "124:456"
    stop_grace_period: 1s
  side:
    image: alpine
    pid: "service:web"
    command: ["sleep", "120"]
    stop_grace_period: 1s
""")
        stack = ("compose", "-p", "identity")
        run(*stack, "up", "-d")
        assert ids(*stack, "exec", "-T", "-u", "root", "web") == ["0", "0"]
        assert ids(*stack, "exec", "--user=123:456", "web") == ["123", "456"]
        assert ids(*stack, "exec", "-T", "web") == ["124", "456"]
        assert ids(*stack, "exec", "-T", "side") == ["65534", "65534"]
        run(*stack, "exec", "-T", "-u", "root", "side", "id", fail=True)
        assert ids(*stack, "exec", "-T", "side") == ["65534", "65534"]
        original = run(*stack, "ps", "-q", "web")
        before = set(run("ps", "-aq").splitlines())
        assert ids(*stack, "run", "--rm", "-T", "--no-deps", "web") == ["124", "456"]
        assert ids(*stack, "run", "--rm", "-T", "-u", "234:345", "web") == ["234", "345"]
        assert ids(*stack, "run", "--rm", "-T", "--user=nobody", "web") == ["65534", "65534"]
        run(*stack, "run", "--rm", "-T", "-u", "root", "web", "id", fail=True)
        assert set(run("ps", "-aq").splitlines()) == before
        run(*stack, "up", "-d")
        assert run(*stack, "ps", "-q", "web") == original
        assert ids(*stack, "exec", "-T", "web") == ["124", "456"]
        run(*stack, "down")
    except Exception:
        print(run("engine", "logs")[-1000:])
        raise
    finally:
        run("engine", "stop")
