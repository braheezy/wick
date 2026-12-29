"""Check Docker CLI env-file semantics through Wick and the stock Docker client."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], WICK_HOST="host", WICK_UNREQUESTED="hidden",
               WICK_TEST_SECRET="fixture-secret")
    root = Path(home)
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    (root / "first.env").write_bytes(("\ufeff  # comment\r\n"
        "\u00a0WICK_UNICODE=unicode\r\nWICK_FILE=first\r\nWICK_HOST\nWICK_MISSING\nWICK_EMPTY=fallback\n"
        "WICK_QUOTED='literal'\nWICK_DOLLAR=$WICK_HOST\nWICK_SPACES=  two words  \n"
        "WICK_HASH=value # literal\nWICK_REMOVE=file\n").encode())
    (root / "second.env").write_text("WICK_FILE=second\nWICK_OVERRIDE=file\nWICK_REMOVE\n")
    (root / "bad-key.env").write_text("BAD KEY=value\n")
    (root / "bad-utf8.env").write_bytes(b"BAD=\xff\n")
    (root / "long-line.env").write_text("LONG=" + "x" * (64 * 1024) + "\n")
    (root / "bom-long.env").write_bytes(b"\xef\xbb\xbfA=" + b"x" * (64 * 1024 - 5))
    (root / "large.env").write_text("#" * (256 * 1024 + 1))
    (root / "too-many.env").write_text("".join(f"VAR_{i}=x\n" for i in range(65)))
    (root / "expansion.env").write_text("WICK_LARGE\n" * 300)
    os.mkfifo(root / "pipe.env")

    def run(*args, prefix=(wick,), fail=False, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=timeout)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    for path in ("missing.env", "bad-key.env", "bad-utf8.env", "long-line.env", "bom-long.env", "large.env",
                 "too-many.env", "pipe.env"):
        run("run", "--rm", "--env-file", path, "alpine", "true", fail=True, timeout=10)
    env["WICK_LARGE"] = "x" * (16 * 1024)
    run("run", "--rm", "--env-file", "expansion.env", "alpine", "true", fail=True, timeout=10)
    del env["WICK_LARGE"]
    run("create", "-e", "=invalid", "alpine", "true", fail=True)
    assert not (root / ".wick").exists()

    # Explicit -e always wins, including flags preceding the files.
    flags = ("-e", "WICK_OVERRIDE=explicit", "--env-file", "first.env", "--env-file=second.env",
             "-e", "WICK_EMPTY=", "-e", "WICK_REMOVE")
    script = '''
        test "$WICK_FILE" = second && test "$WICK_OVERRIDE" = explicit
        test "$WICK_UNICODE" = unicode
        test "$WICK_HOST" = host && test -z "${WICK_MISSING+x}${WICK_UNREQUESTED+x}"
        test "${WICK_EMPTY+x}" = x && test -z "$WICK_EMPTY"
        test "$WICK_QUOTED" = "'literal'" && test "$WICK_DOLLAR" = '$WICK_HOST'
        test "$WICK_SPACES" = '  two words  ' && test "$WICK_HASH" = 'value # literal'
        test -z "${WICK_REMOVE+x}"
        echo ok
    '''
    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        for client in ((wick,), docker):
            assert run("run", "--rm", *flags, "alpine", "sh", "-ec", script, prefix=client) == "ok"
            container = run("container", "create", *flags, "alpine", "sh", "-ec", script, prefix=client)
            run("start", container, prefix=client)
            assert run("wait", container, prefix=client) == "0"
            assert run("logs", container, prefix=client) == "ok"
            run("rm", container, prefix=client)
            container = run("run", "-d", "--env-file=first.env", "alpine", "sleep", "300", prefix=client)
            assert run("container", "exec", *flags, container, "sh", "-ec", script, prefix=client) == "ok"
            assert run("exec", "--env-file=second.env", container, "printenv", "WICK_REMOVE", prefix=client) == "file"
            assert run("exec", container, "printenv", "WICK_FILE", prefix=client) == "first"
            assert run("exec", container, "printenv", "WICK_REMOVE", prefix=client) == "file"
            run("rm", "-f", container, prefix=client)
        assert run("run", "--rm", "alpine", "echo", "--env-file", "guest.env") == "--env-file guest.env"
        assert run("run", "--rm", "--env-file=first.env", "--secret", "id=probe,env=WICK_TEST_SECRET",
                   "-e", "WICK_FILE=override", "alpine", "sh", "-ec",
                   'test "$WICK_FILE" = override && test "$(cat /run/secrets/probe)" = fixture-secret && echo ok') == "ok"
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified Docker env files, literal parsing, precedence, exec, secrets and cleanup")
