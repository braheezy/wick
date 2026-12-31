"""Verify Compose command environment inheritance and env files in a disposable VM."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], WICK_SHELL="shell", WICK_UNREQUESTED="private")
    config = Path(home, ".docker/config.json")
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    project = Path(home, "project")
    project.mkdir()
    (project / ".env").write_text("WICK_SHELL=project\nWICK_PROJECT_ONLY=project\nWICK_UNREQUESTED_FILE=private\n")
    (project / "service.env").write_text("WICK_FILE_ONLY=service-file\nWICK_SERVICE_FILE=retained\n")
    (project / "compose.yaml").write_text("""services:
  app:
    image: alpine
    command: [sleep, '300']
    stop_grace_period: 1s
    env_file: service.env
    environment:
      WICK_MISSING: fallback
      WICK_EMPTY: service
      WICK_CHOICE: service
      WICK_DUPLICATE: service
""")
    # Paths are relative to the invocation directory, even with -f in another directory.
    Path(home, "first.env").write_text("""WICK_FILE_ONLY=one
WICK_CHOICE=file
WICK_EMPTY=file
WICK_FROM_SHELL=$WICK_SHELL
WICK_FILE_LOCAL=$WICK_FILE_ONLY
WICK_HIDDEN=$WICK_UNREQUESTED_FILE
WICK_HIDDEN_HOST=$WICK_UNREQUESTED
WICK_LITERAL='literal $WICK_SHELL'
WICK_QUOTED="two words"
WICK_INDEX[0]="\\0123-$WICK_CHOICE"
""")
    Path(home, "second.env").write_text("WICK_FILE_ONLY=two\nWICK_SECOND=$WICK_FILE_ONLY\n")
    Path(home, "override.env").write_text("WICK_PROJECT_ONLY=override\n")
    Path(home, "invalid.env").write_text("VAR='unclosed\n")
    os.mkfifo(Path(home, "pipe.env"))
    stack = ("compose", "-f", "project/compose.yaml", "-p", "command-env")
    one_off = (*stack, "run", "--rm", "-T", "--no-deps")

    def run(*args, fail=False, prefix=(wick,)):
        result = subprocess.run([*prefix, *args], cwd=home, env=env, timeout=90,
                                capture_output=True, text=True)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    for path in ("missing.env", "invalid.env", "pipe.env"):
        run(*one_off, "--env-from-file", path, "app", "true", fail=True)
    run(*one_off, "-e", "=invalid", "app", "true", fail=True)
    assert not Path(home, ".wick").exists()
    try:
        run(*one_off, "--env-from-file", "first.env", "--env-from-file=second.env",
            "-e", "WICK_SHELL", "-e", "WICK_PROJECT_ONLY", "-e", "WICK_CHOICE=explicit",
            "-e", "WICK_EMPTY=", "-e", "WICK_MISSING", "-e", "WICK_DUPLICATE=first",
            "-e", "WICK_DUPLICATE", "app", "sh", "-ec", '''
            test "$WICK_SHELL" = shell
            test "$WICK_PROJECT_ONLY" = project
            test "$WICK_CHOICE" = explicit
            test "${WICK_EMPTY+x}" = x && test -z "$WICK_EMPTY"
            test "$WICK_MISSING" = fallback
            test "$WICK_DUPLICATE" = service
            test "$WICK_FILE_ONLY" = one && test "$WICK_SERVICE_FILE" = retained
            test "$WICK_FROM_SHELL" = shell
            test "$WICK_FILE_LOCAL" = one
            test "$WICK_SECOND" = one
            test "${WICK_HIDDEN+x}" = x && test -z "$WICK_HIDDEN"
            test "${WICK_HIDDEN_HOST+x}" = x && test -z "$WICK_HIDDEN_HOST"
            test -z "${WICK_UNREQUESTED+x}${WICK_UNREQUESTED_FILE+x}"
            test "$WICK_LITERAL" = 'literal $WICK_SHELL'
            test "$WICK_QUOTED" = 'two words'
            ''')
        assert run(*one_off, "--env-from-file", "first.env", "-e", "WICK_CHOICE=explicit",
                   "app", "printenv", "WICK_INDEX[0]") == "S-explicit"
        assert not run("ps", "-aq")
        run(*stack, "up", "-d")
        original = run(*stack, "ps", "-q", "app")
        run(*stack, "exec", "-T", "-e", "WICK_SHELL", "-e", "WICK_PROJECT_ONLY", "-e", "WICK_MISSING",
            "-e", "WICK_EMPTY=", "-e", "WICK_DUPLICATE=first", "-e", "WICK_DUPLICATE", "app", "sh", "-ec", '''
            test "$WICK_SHELL" = shell && test "$WICK_PROJECT_ONLY" = project
            test -z "${WICK_MISSING+x}${WICK_DUPLICATE+x}"
            test "${WICK_EMPTY+x}" = x && test -z "$WICK_EMPTY"
            ''')
        assert run(*stack, "--env-file", "override.env", "exec", "-T", "-e", "WICK_PROJECT_ONLY",
                   "app", "printenv", "WICK_PROJECT_ONLY") == "override"
        docker = ("docker", "-H", run("engine", "socket"))
        for prefix in ((wick,), docker):
            run("exec", "-e", "WICK_MISSING", "-e", "WICK_SHELL", original, "sh", "-ec",
                'test -z "${WICK_MISSING+x}" && test "$WICK_SHELL" = shell', prefix=prefix)
            assert run("exec", "-t", original, "printenv", "TERM", prefix=prefix) == "xterm"
            run("exec", "-t", "-e", "TERM", original, "printenv", "TERM", prefix=prefix, fail=True)
        run(*stack, "up", "-d")
        assert run(*stack, "ps", "-q", "app") == original
        run(*stack, "exec", "-T", "app", "sh", "-ec", '''
            test "$WICK_MISSING" = fallback && test "$WICK_EMPTY" = service
            test "$WICK_CHOICE" = service && test "$WICK_DUPLICATE" = service
            test "$WICK_FILE_ONLY" = service-file && test "$WICK_SERVICE_FILE" = retained
            test -z "${WICK_SHELL+x}${WICK_PROJECT_ONLY+x}"
            ''')
        run(*stack, "down")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified command env files, precedence, inheritance, unsets, and unchanged services")
