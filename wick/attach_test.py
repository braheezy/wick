"""Docker CLI stream and PTY checks in a disposable two-slot VM."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import fcntl
import hashlib
import json
import os
import pty
import select
import signal
import struct
import subprocess
import termios
import time


def interactive(bench):
    master, slave = pty.openpty()

    def size(rows, columns):
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))

    def until(needle):
        data = bytearray()
        deadline = time.monotonic() + 5
        while needle not in data and len(data) < 8192:
            if not select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
                break
            data.extend(os.read(master, 4096))
        if needle not in data:
            raise RuntimeError(("missing tty output", needle, data, child.poll()))
        return data

    cmd = ("trap 'exit 7' INT; test -t 0 && test -t 1 && test -t 2 || exit 9; "
           "printf 'ready\\n' >/dev/tty; read line; stty size; "
           "printf 'got=%s\\n' \"$line\" >&2; read again")
    try:
        size(25, 82)
        child = subprocess.Popen(["docker", "run", "--name", "term", "--rm", "-it",
                                  "alpine", "sh", "-ec", cmd],
                                 env=bench.env, stdin=slave, stdout=slave, stderr=slave)
        try:
            until(b"ready\r\n")
            size(37, 117)
            child.send_signal(signal.SIGWINCH)
            for _ in range(100):
                if any(b"/resize?" in line and b"w=117" in line for line in
                       os.pread(bench.log_fd, 65536, 0).splitlines()):
                    break
                time.sleep(.01)
            os.write(master, b"hello\r")
            data = until(b"got=hello\r\n")
            os.write(master, b"\x03")
            if b"37 117\r\n" not in data or child.wait(timeout=5) != 7:
                raise RuntimeError(("resize or exit", data, child.returncode))
        finally:
            child.kill()
            child.wait(timeout=5)
    finally:
        os.close(slave)
        os.close(master)


def stalled(bench, stack):
    from lifecycle_bench import subscribe
    container = bench.api("POST", "/containers/create?name=slow", dict(
        Image="alpine", Cmd=["sh", "-ec", "head -c 16777216 /dev/zero; exec sleep 60"],
        AttachStdout=True, HostConfig=dict(NetworkMode="none", AutoRemove=True)))
    base = "/containers/" + container["Id"]
    output = subscribe(stack, bench.path, base+"/attach?stream=1&stdout=1", True)
    wait = subscribe(stack, bench.path, base+"/wait?condition=removed", False)
    bench.api("POST", base+"/start")
    if output.read(1) != b"\x01":
        raise RuntimeError("no stdout")
    if bench.cli("run", "--rm", "alpine", "echo", "sibling", timeout=5) != b"sibling\n":
        raise RuntimeError("sibling stalled")
    if select.select([wait], [], [], .05)[0]:
        raise RuntimeError("producer exited before client drained")
    return wait


def run(bench):
    bench.cli("pull", "-q", "alpine", timeout=300)
    import logs_test
    logs_test.run(bench.cli, bench.env, True)
    for n in (0, 1, 15, 16, 17, 4097, 8191, 8192, 8193, 65535, 65536, 65537,
              131071, 131072, 131073, 2**20 + 13):
        data = os.urandom(n)
        got = bench.cli("run", "--rm", "-i", "alpine", "cat", data=data, timeout=10)
        if got != data:
            raise RuntimeError(("duplex", n, len(got), got[:32]))
    print("Verified binary pipes, partial chunks and EOF", flush=True)
    with ThreadPoolExecutor(2) as pool:
        chunks = [os.urandom(2**20 + n) for n in (1, 7)]
        jobs = [pool.submit(bench.cli, "run", "--rm", "-i", "alpine", "cat",
                            data=data, timeout=10) for data in chunks]
        if [job.result() for job in jobs] != chunks:
            raise RuntimeError("crossed concurrent streams")
    print("Verified concurrent duplex streams", flush=True)
    result = subprocess.run(["docker", "run", "--rm", "alpine", "sh", "-ec",
                             "head -c 131073 /dev/zero >&2; echo done; exit 6"],
                            env=bench.env, capture_output=True, timeout=10)
    if (result.returncode, result.stdout, result.stderr) != (6, b"done\n", bytes(131073)):
        raise RuntimeError(("stderr or status", result.returncode, len(result.stderr)))
    # Exercise output-only coalescing across packet boundaries. The
    # producer stops after a partial burst and reports its own digest.
    size = 4 * 1024 * 1024 + 8193
    cmd = (f"head -c {size} /dev/urandom >/tmp/payload; "
           f"head -c {size} /tmp/payload; sha256sum /tmp/payload >&2")
    result = subprocess.run(["docker", "run", "--rm", "alpine", "sh", "-ec", cmd],
                            env=bench.env, capture_output=True, timeout=10, check=True)
    digest = hashlib.sha256(result.stdout).hexdigest().encode()
    if len(result.stdout) != size or result.stderr.split() != [digest, b"/tmp/payload"]:
        raise RuntimeError("corrupt batched output")
    print("Verified batched binary stdout and partial final packet", flush=True)
    with ExitStack() as stack:
        wait = stalled(bench, stack)
        bench.cli("rm", "-f", "slow", timeout=5)
        if json.loads(wait.read(512))["StatusCode"] != 137:
            raise RuntimeError("unexpected stalled writer status")
    print("Verified stalled reader isolation, forced removal and wait", flush=True)
    interactive(bench)
    print("Verified Docker -it, controlling terminal, resize, merged stderr and Ctrl-C", flush=True)
    if b"request rejected" in os.pread(bench.log_fd, 65536, 0):
        raise RuntimeError("unexpected API rejection")
    if bench.cli("ps", "-aq"):
        raise RuntimeError("leaked slot")
    with ExitStack() as stack:
        wait = stalled(bench, stack)
        bench.api("POST", "/wick/shutdown")
        code = json.loads(wait.read(512))["StatusCode"]
        if code not in (137, 143):
            raise RuntimeError(("shutdown status", code))
    print("Verified shutdown under output backpressure", flush=True)
