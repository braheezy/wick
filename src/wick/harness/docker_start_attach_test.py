"""Compare native and stock Docker attached start, stdin and next-exit waits."""
import fcntl
import os
import pty
import select
import struct
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import termios
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    root = Path(home)
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, prefix=(wick,), code=0, data=None, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, text=True, input=data,
                                capture_output=True, timeout=timeout)
        if code is None:
            assert result.returncode != 0, (args, result.stdout, result.stderr)
        else:
            assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip(), result.stderr.strip()

    run("start", "-a", "one", "two", code=None, timeout=10)
    run("container", "start", "-i", code=None, timeout=10)
    assert not (root / ".wick").exists()

    def create(*args, prefix):
        return run("create", *args, prefix=prefix)[0]

    def start_tty(container, prefix):
        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 31, 97, 0, 0))
        child = subprocess.Popen([*prefix, "start", "-ai", container], cwd=root, env=env,
                                 stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
        output = bytearray()

        def expect(token):
            deadline = time.monotonic() + 8
            while token not in output:
                assert time.monotonic() < deadline, (token, output, child.poll())
                if select.select([master], [], [], .1)[0]:
                    output.extend(os.read(master, 4096))

        try:
            expect(b"ready")
            os.write(master, b"tty input\n")
            expect(b"got:tty input")
            assert child.wait(timeout=10) == 7, output
            assert termios.tcgetattr(slave) == saved
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=10)
            os.close(master)
            os.close(slave)

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket")[0])
        for client in ((wick,), docker):
            # The second attached start must wait for the new exit rather
            # than reporting the retained root's previous status code.
            container = create("alpine", "sh", "-ec", """
                if [ -f /tmp/started ]; then
                    echo second; echo second-error >&2; exit 23
                fi
                touch /tmp/started
                echo first; echo first-error >&2; exit 17
            """, prefix=client)
            assert run("container", "start", "--attach", container, prefix=client, code=17) == (
                "first", "first-error")
            assert run("start", container, "-a", prefix=client, code=23) == (
                "second", "second-error")
            assert run("wait", container, prefix=client)[0] == "23"
            run("rm", container, prefix=client)

            # Running pool containers currently reject new attach clients.
            # A rejected attached start must leave the running process intact.
            container = run("run", "-d", "alpine", "sleep", "300", prefix=client)[0]
            run("start", "-a", container, prefix=client, code=None)
            assert run("inspect", "-f", "{{.State.Running}}", container, prefix=client)[0] == "true"
            run("rm", "-f", container, prefix=client)

            for flag in ("-i", "-ai"):
                container = create("-i", "alpine", "sh", "-ec",
                                   'read -r line; printf "read:%s\\n" "$line"', prefix=client)
                assert run("start", flag, container, prefix=client, data="two words\n")[0] == "read:two words"
                run("rm", container, prefix=client)

            container = create("alpine", "echo", "closed-input", prefix=client)
            assert run("start", "-i", container, prefix=client, data="ignored\n")[0] == "closed-input"
            run("rm", container, prefix=client)

            container = create("--rm", "alpine", "sh", "-ec", "echo removed; exit 19", prefix=client)
            assert run("start", "-a", container, prefix=client, code=19)[0] == "removed"
            run("inspect", container, prefix=client, code=None)

            container = create("-t", "alpine", "sh", "-ec", "echo terminal; sleep 1", prefix=client)
            assert run("start", "-a", container, prefix=client)[0] == "terminal"
            run("rm", container, prefix=client)

            container = create("-it", "alpine", "sh", "-ec",
                               'echo ready; read -r line; echo "got:$line"; exit 7', prefix=client)
            start_tty(container, client)
            run("rm", container, prefix=client)

            first = create("alpine", "true", prefix=client)
            second = create("alpine", "true", prefix=client)
            run("start", "-a", first, second, prefix=client, code=None)
            assert run("start", first, second, prefix=client)[0].splitlines() == [first, second]
            for container in (first, second):
                assert run("wait", container, prefix=client)[0] == "0"
                run("rm", container, prefix=client)

        # A failed resume must release its pre-start attachment and waiter
        # so another attached start can succeed once the port is available.
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        container = create("-p", f"127.0.0.1:{port}:80", "alpine", "echo", "ready", prefix=(wick,))
        assert run("start", "-a", container)[0] == "ready"
        with socket.socket() as busy:
            busy.bind(("127.0.0.1", port))
            busy.listen()
            run("start", "-a", container, code=None, timeout=10)
        assert run("start", "-a", container)[0] == "ready"
        run("rm", container)
        assert not run("ps", "-aq")[0]
    finally:
        run("engine", "stop")
    print("Verified Docker attached starts, interactive input, next-exit codes, auto-removal and retry cleanup")
