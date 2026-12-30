"""Exercise logs and non-TTY exec streams in a disposable Wick VM."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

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

    def pipe(data, *args):
        return subprocess.run([binary, "exec", "-i", "app", *args], input=data,
                              capture_output=True, env=env, cwd=tmp, timeout=20)

    try:
        run("run", "-d", "--name", "app", "alpine", "sh", "-c",
            "seq 60; echo ready >&2; exec sleep 120")
        for _ in range(40):
            if "sleep" in run("exec", "app", "ps", "aux"):
                break
            time.sleep(0.05)
        else:
            raise AssertionError("service did not reach sleep")
        # A detached entrypoint and noninteractive exec both need a valid
        # stdin that returns EOF. Python sets sys.stdin to None for a bad fd.
        assert run("exec", "app", "readlink", "/proc/1/fd/0").strip() == "/dev/null"
        assert run("exec", "app", "sh", "-c", "test -c /dev/stdin && cat && echo eof").strip() == "eof"
        for count in (30, 50):
            lines = run("logs", "--tail", str(count), "app").splitlines()
            assert lines == [str(n) for n in range(61 - len(lines), 61)], lines
            assert len(lines) in (count - 1, count), lines
        for age in ("2m", "5m"):
            assert len(run("logs", "app", "--since=" + age).splitlines()) == 60
        assert not run("logs", "--tail=0", "app")
        assert not run("logs", "--since=2099-01-01T00:00:00Z", "app")
        for size in (0, 7, 131072, 1048593):
            data = os.urandom(size)
            result = pipe(data, "cat")
            assert result.returncode == 0, (result.returncode, result.stderr[:300])
            assert result.stdout == data, (size, len(result.stdout))
        result = pipe(b"hello", "sh", "-c", "cat; echo bad >&2; exit 23")
        assert (result.returncode, result.stdout, result.stderr) == (23, b"hello", b"bad\n"), result
        assert len(run("exec", "app", "seq", "50000").splitlines()) == 50000
        assert len(run("logs", "app").splitlines()) == 60
        with subprocess.Popen([binary, "exec", "app", "head", "-c", "4194304", "/dev/zero"],
                              env=env, cwd=tmp, stdout=subprocess.PIPE) as blocked:
            time.sleep(0.3)
            assert blocked.poll() is None
            assert "app" in run("ps")
            assert len(blocked.communicate(timeout=15)[0]) == 4194304
            assert blocked.returncode == 0
        (home / "compose.yaml").write_text("""
services:
  web:
    image: alpine
    command: ["sleep", "120"]
    stop_grace_period: 1s
  data-init:
    image: alpine
    command: ["sh", "-c", "echo begin; sleep 1; echo done"]
""")
        run("compose", "-p", "duplex", "up", "-d")
        log = run("compose", "-p", "duplex", "logs", "-f", "data-init")
        assert log.splitlines() == ["data-init-1 | begin", "data-init-1 | done"], log
        cmd = [binary, "compose", "-p", "duplex", "exec", "-T", "web"]
        for _ in range(10):
            data = os.urandom(512345)
            result = subprocess.run([*cmd, "sh", "-c", "head -c 300000 /dev/zero; cat"],
                                    input=data, capture_output=True, env=env, cwd=tmp, timeout=20)
            assert result.returncode == 0, result.stderr[:300]
            assert result.stdout == bytes(300000) + data, len(result.stdout)
        one_off = [binary, "compose", "-p", "duplex", "run", "--rm", "-T"]
        for flags in ([], ["-i"], ["--interactive"], ["--interactive=true"]):
            data = os.urandom(512345)
            result = subprocess.run([*one_off, *flags, "web", "sh", "-c",
                                     "head -c 300000 /dev/zero; cat; exit 23"],
                                    input=data, capture_output=True, env=env, cwd=tmp, timeout=45)
            assert result.returncode == 23, result.stderr[-300:]
            assert result.stdout == bytes(300000) + data
        result = subprocess.run([*one_off, "--interactive=false", "web", "cat"],
                                input=b"ignored", capture_output=True, env=env, cwd=tmp, timeout=45)
        assert result.returncode == 0 and result.stdout == b"", result
        assert len(run("compose", "-p", "duplex", "ps", "-aq", "web").splitlines()) == 1
        run("compose", "-p", "duplex", "down")
    except Exception as err:
        if isinstance(err, subprocess.TimeoutExpired):
            print("output bytes", len(err.output or b""), str(err.stderr)[-90:])
        print(run("engine", "logs")[-1000:])
        raise
    finally:
        run("engine", "stop")
