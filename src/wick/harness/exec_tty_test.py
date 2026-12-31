"""Exercise Docker and Compose exec on an actual host terminal, isolated from the user."""
import fcntl
import json
import struct
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import sys
import tempfile
import termios
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    root = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp, TERM="xterm")
    (root / "compose.yaml").write_text("""
services:
  web:
    image: busybox:1.37
    command: ["sleep", "300"]
    stop_grace_period: 1s
""")
    stack = (wick, "compose", "-p", "terminal")

    def run(*args):
        return subprocess.check_output(args, env=env, cwd=root, timeout=90)

    def session(*args):
        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 31, 97, 0, 0))
        child = subprocess.Popen(args, stdin=slave, stdout=slave, stderr=slave, cwd=root,
                                 env=env, start_new_session=True)
        data = bytearray()

        def expect(token):
            deadline = time.monotonic() + 8
            while token not in data:
                if time.monotonic() >= deadline or len(data) > 65536:
                    raise RuntimeError((args, token, child.poll(), data[-600:]))
                if select.select([master], [], [], 0.1)[0]:
                    data.extend(os.read(master, 4096))
                elif child.poll() is not None:
                    raise RuntimeError((args, token, child.returncode, data[-600:]))

        try:
            expect(b"31 97\r\n")
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 43, 125, 0, 0))
            os.killpg(child.pid, signal.SIGWINCH)
            for _ in range(20):
                os.write(master, b"stty size\n")
                if select.select([master], [], [], 0.2)[0]:
                    data.extend(os.read(master, 4096))
                if b"43 125\r\n" in data:
                    break
                time.sleep(0.05)
            expect(b"43 125\r\n")
            os.write(master, b"echo shell-$MARKER >&2\n")
            expect(b"shell-ok\r\n")
            os.write(master, b"sleep 60\n")
            time.sleep(0.2)
            os.write(master, b"\x03")
            os.write(master, b"echo alive-$MARKER\n")
            expect(b"alive-ok\r\n")
            os.write(master, b"exit 17\n")
            assert child.wait(timeout=8) == 17, data
            assert termios.tcgetattr(slave) == saved, (termios.tcgetattr(slave), saved)
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()
            os.close(master)
            os.close(slave)

    try:
        run(*stack, "up", "-d")
        script = 'test "$PWD" = /tmp && test "$(id -u)" = 123 && test "$TERM" = xterm && test -t 0 && test -t 1 && test -t 2 && stty size </dev/tty || exit 44; exec sh -i'
        args = ("-u", "123:456", "-e", "MARKER=ok", "-w", "/tmp")
        socket = run(wick, "engine", "socket").decode().strip()
        session("docker", "--host", socket, "exec", "-it", *args, "terminal-web-1", "sh", "-c", script)
        session(wick, "exec", "-it", *args, "terminal-web-1", "sh", "-c", script)
        session(*stack, "exec", *args, "web", "sh", "-c", script)
        session(*stack, "exec", "--tty=false", *args, "web", "sh", "-c", script)
        session(wick, "run", "--rm", "-it", *args, "busybox:1.37", "sh", "-c", script)
        session(*stack, "run", "--rm", "-t", *args, "web", "sh", "-c", script)
        session(*stack, "run", "--rm", "--tty", *args, "web", "sh", "-c", script)
        session(*stack, "run", "--rm", *args, "web", "sh", "-c", script)
        assert run(wick, "exec", "-t", "terminal-web-1", "sh", "-c", "test -t 1 && echo tty") == b"tty\r\n"
        for flags in (("-T",), ("--tty",), ("-T", "-t")):
            assert run(*stack, "exec", *flags, "web", "sh", "-c", "test ! -t 1 && echo pipe") == b"pipe\n"
        for flags in (("-t",), ("--tty",), ("-t=false", "--tty")):
            for command in (("create",), ("container", "create")):
                container = run(wick, *command, *flags, "busybox:1.37", "sh", "-c",
                                "test -t 1 && test -t 2 && echo tty").decode().strip()
                try:
                    config = json.loads(run(wick, "inspect", container))[0]["Config"]
                    assert config["Tty"] and not config["OpenStdin"], config
                    run(wick, "start", container)
                    assert run(wick, "wait", container) == b"0\n"
                    assert run(wick, "logs", container) == b"tty\r\n"
                finally:
                    run(wick, "rm", "-f", container)
            for command in (("run",), ("container", "run")):
                assert run(wick, *command, "--rm", *flags, "busybox:1.37", "sh", "-c",
                           "test -t 1 && echo tty") == b"tty\r\n"
        for flags in (("-t=false",), ("--tty=false",), ("-T",)):
            assert run(*stack, "run", "--rm", *flags, "web", "sh", "-c",
                       "test ! -t 1 && echo pipe") == b"pipe\n"
        container = run(*stack, "run", "-d", "-t", "-i=false", "web", "sh", "-c",
                        "test -t 1 && echo tty").decode().strip()
        try:
            config = json.loads(run(wick, "inspect", container))[0]["Config"]
            assert config["Tty"] and not config["OpenStdin"], config
            assert run(wick, "wait", container) == b"0\n"
            assert run(wick, "logs", container) == b"tty\r\n"
        finally:
            run(wick, "rm", "-f", container)
        run(*stack, "down")
    except Exception:
        print(run(wick, "engine", "logs")[-600:])
        raise
    finally:
        run(wick, "engine", "stop")
