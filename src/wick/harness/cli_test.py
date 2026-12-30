"""Docker CLI 29.10.2 image, lifecycle and network integration. No credentials or existing daemon."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import http.client
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

LIMIT = 20


def relay(source, target, response, output):
    """Forward opaque bytes until Wick closes this HTTP connection."""
    inputs = [source, response]
    remaining = 128 * 1024
    while remaining > 0:
        ready, _, _ = select.select(inputs, [], [], 20)
        if not ready:
            raise TimeoutError("idle CLI connection")
        for fd in ready:
            data = os.read(fd, 8192)
            if not data:
                if fd == response:
                    return
                inputs.remove(fd)
                continue
            remaining -= len(data)
            out = target if fd == source else output
            while data:
                written = os.write(out, data)
                if not written:
                    raise IOError("stalled CLI relay")
                data = data[written:]
    raise ValueError("fixture exceeded connection budget")


def dial():
    # Local test double for the ssh command used by Docker's dial-stdio transport.
    # Claim in request order, since Docker can also open speculative connections.
    signal.alarm(25)
    if sys.argv[-2:] != ["wick.invalid", "docker system dial-stdio"]:
        raise ValueError(sys.argv)
    first = os.read(0, 8192)
    if not first:
        return
    root = Path(__file__).parent
    for index in range(LIMIT):
        try:
            (root / f"used{index}").mkdir()
        except FileExistsError:
            continue
        with open(root / f"in{index}", "wb", buffering=0) as request:
            with open(root / f"out{index}", "rb", buffering=0) as response:
                if request.write(first) != len(first):
                    raise IOError("short CLI request")
                relay(0, request.fileno(), response.fileno(), 1)
        return
    raise RuntimeError("too many CLI connections")


def connected(stack, root, env):
    # Each request gets one preconnected Unix stream. Only the transport changes.
    helper = root / "ssh"
    helper.write_text(f"#!{sys.executable}\n" + Path(__file__).read_text())
    helper.chmod(0o700)
    env["PATH"] = str(root) + os.pathsep + env["PATH"]
    env["DOCKER_HOST"] = "ssh://wick.invalid"
    pool = stack.enter_context(ThreadPoolExecutor(max_workers=LIMIT))
    sockets = []
    workers = []
    for index in range(LIMIT):
        client, server = socket.socketpair()
        stack.enter_context(server)
        sockets.append(server)
        paths = [root / f"{name}{index}" for name in ("in", "out")]
        for path in paths:
            os.mkfifo(path, 0o600)
        workers.append(pool.submit(bridge, client, *paths))
    return sockets, workers


def bridge(client, incoming, outgoing):
    # Open both ends so unused slots also terminate when the VM closes the socket.
    with client, open(incoming, "r+b", buffering=0) as request:
        with open(outgoing, "r+b", buffering=0) as response:
            relay(request.fileno(), client.fileno(), client.fileno(), response.fileno())


def commands(program, mode):
    alpine = (["alpine", "echo", "hello from wisp"], (0, b"hello from wisp\n", b""))
    if not program:
        fixture = (["--network=none", "wick-fixture:latest"], (7, b"wick stdout\n", b"wick stderr\n"))
        if mode == "--pull":
            return fixture, fixture
        return (alpine[0], None), fixture, fixture
    default = (["wick-test"], (0, b"default\n", b""))
    override = (["wick-test", "override"], (0, b"override\n", b""))
    return {
        None: (default, override),
        "--root-run": ((["--read-only", "wick-test", "check-root"], (0, b"read-only\n", b"")),
                       (["wick-test", "check-root"], (0, b"writable\n", b""))),
        "--policy-run": ((["wick-test", "policy"], (0, b"restricted\n", b"")), default),
        "--resources-failure": ((["--pids-limit=1", "wick-missing"], (127, b"", b"")),
                                (["--pids-limit=2", "wick-test"], default[1])),
        "--resources-run": ((["--memory=16m", "wick-test", "pressure"], (137, b"", b"")),
                            (["wick-test", "pressure"], (0, b"allocated\n", b""))),
        "--repeat": (default, default),
        "--pull": (alpine, alpine),
        "--failures": ((["wick-missing"], (127, b"", b"")),
                       (["wick-test", "fail"], (9, b"", b"diagnostic\n"))),
        "--disconnect": ((["wick-test"], (125, b"", b"")), override),
        "--timeout": ((["wick-test", "timeout"], (124, b"", b"")), default),
        "--overflow": ((["wick-test", "overflow"], (125, b"", b"")), default),
    }[mode]


def detached_runs(docker, env, stage, live, limits):
    def cli(*args, success=True):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=12)
        if (result.returncode == 0) != success:
            raise RuntimeError(result)
        return result.stdout, result.stderr

    name = "wick-service"
    if limits:
        cli("run", "-d", "-p", "127.0.0.1:8080:80", "wick-test", "service", success=False)
        cli("run", "-d", "--name", name, "wick-test", "noisy")
        code = cli("wait", name)[0]
        logs = cli("logs", name)
        if code != b"0\n" or logs != (b"x" * 4096, b""):
            raise RuntimeError(("unexpected output limit result", code, len(logs[0]), logs[1][:100]))
        cli("rm", name)
        cli("run", "-d", "--rm", "--name", name, "wick-test", "service")
        cli("kill", name)
        if (Path(stage) / "launch").exists():
            raise RuntimeError("auto-removal leaked the staged image")
        return
    command = ("wick-test", "service")
    if live:
        script = ("trap 'echo stopped; exit 0' TERM; echo 'service started'; "
                  "echo 'second line'; echo diagnostic >&2; while :; do sleep 1; done")
        command = ("alpine", "sh", "-c", script)
    first = cli("run", "-d", "--name", name, *command)[0].strip()
    if first != f"{1:064d}".encode():
        raise RuntimeError(("unexpected id", first))
    state = cli("inspect", "--format", "{{.State.Status}}", name)[0]
    if state != b"running\n":
        raise RuntimeError(state)
    if cli("ps", "--format", "{{.Names}} {{.State}}")[0] != b"wick-service running\n":
        raise RuntimeError("missing running container")
    cli("rm", name, success=False)
    expected = b"service started\nsecond line\n", b"diagnostic\n"
    for _ in range(20):
        logs = cli("logs", name)
        if logs == expected:
            break
        time.sleep(0.05)
    else:
        raise RuntimeError(("missing live logs", logs))
    time.sleep(5.1)
    if cli("inspect", "--format", "{{.State.Running}}", name)[0] != b"true\n":
        raise RuntimeError("detached process hit the foreground deadline")
    with ThreadPoolExecutor(max_workers=1) as pool:
        waiter = pool.submit(cli, "wait", name)
        time.sleep(0.15)
        if waiter.done():
            raise RuntimeError(("early wait", waiter.result()))
        cli("stop", "-t", "3" if live else "0", name)
        code = b"0\n" if live else b"137\n"
        if waiter.result()[0] != code:
            raise RuntimeError("wrong concurrent wait status")
    if live:
        expected = (expected[0] + b"stopped\n", expected[1])
    if cli("wait", name)[0] != code or cli("logs", name) != expected:
        raise RuntimeError("lost exit status or logs")
    if cli("inspect", "-f", "{{.State.Status}}", name)[0] != b"exited\n":
        raise RuntimeError("missing exited state")
    if cli("ps", "-q")[0] or cli("ps", "-a", "--format", "{{.State}}")[0] != b"exited\n":
        raise RuntimeError("wrong list after exit")
    cli("rm", name)
    if cli("ps", "-aq")[0]:
        raise RuntimeError("removed container still listed")
    cli("inspect", name, success=False)
    command = ("alpine", "sleep", "30") if live else ("wick-test", "fail")
    second = cli("run", "-d", "--name", name, *command)[0].strip()
    if second != f"{2:064d}".encode():
        raise RuntimeError(("unexpected second id", second))
    if live:
        cli("kill", name)
    if cli("wait", name)[0] != (b"137\n" if live else b"9\n"):
        raise RuntimeError("missing second exit")
    if cli("logs", name) != (b"", b"" if live else b"diagnostic\n"):
        raise RuntimeError("stale log stream")
    cli("rm", name)
    if (Path(stage) / "launch").exists():
        raise RuntimeError("stale launch file")


def policy_runs(docker, env, stage):
    def cli(*args, status=0):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=12)
        if result.returncode != status:
            raise RuntimeError(result)
        return result.stdout, result.stderr

    for flag in ("--privileged", "--cap-add=SYS_ADMIN", "--user=0", "--pid=host",
                 "--ipc=host", "--uts=host", "--security-opt=seccomp=unconfined",
                 "--security-opt=no-new-privileges=false", "--group-add=42"):
        _, error = cli("run", "-d", flag, "wick-test", "guard-policy", status=125)
        if b"unsupported container security options" not in error or (Path(stage) / "launch").exists():
            raise RuntimeError(("expected policy rejection", flag, error))
    explicit = ("--cap-drop=ALL", "--security-opt=no-new-privileges", "--user=65534:65534")
    for options in ((*explicit, "--read-only"), ()):
        cli("run", "-d", "--name", "svc", *options, "wick-test", "guard-policy")
        fmt = "{{.Config.User}} {{.HostConfig.Privileged}} {{index .HostConfig.CapDrop 0}}"
        if cli("inspect", "-f", fmt, "svc")[0] != b"65534:65534 false ALL\n":
            raise RuntimeError("incorrect inspection policy")
        readonly = "--read-only" in options
        expected = b"true\n" if readonly else b"false\n"
        if cli("inspect", "-f", "{{.HostConfig.ReadonlyRootfs}}", "svc")[0] != expected:
            raise RuntimeError("incorrect root mount inspection")
        expected = b"read-only\n" if readonly else b"writable\n"
        if cli("exec", "svc", "check", "check-root") != (expected, b""):
            raise RuntimeError("incorrect exec root access")
        if cli("logs", "svc") != (b"restricted\n", b""):
            raise RuntimeError("service policy failed")
        cli("exec", "--privileged", "svc", "check", "policy", status=1)
        for flags in ((), ("--privileged=false",), ("--privileged", "--privileged=false")):
            if cli("exec", *flags, "svc", "check", "policy") != (b"restricted\n", b""):
                raise RuntimeError("exec policy failed")
        cli("stop", "-t", "0", "svc")
        cli("rm", "svc")


def blkio_weight_runs(docker, env, stage):
    def cli(*args, status=0):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=25)
        if result.returncode != status:
            raise RuntimeError(result)
        return result.stdout, result.stderr

    service = ("wick-test", "service")
    for weight in ("-1", "65536", "bad"):
        cli("container", "create", "--name", "weight", f"--blkio-weight={weight}",
            *service, status=125)
        if (Path(stage) / "launch").exists():
            raise RuntimeError("invalid weight staged a container")
    # The pinned guest lacks both weight schedulers. Docker discards a
    # nonzero weight with a warning and reports the effective default.
    weight_warning = b"Your kernel does not support Block I/O weight"
    for weight in (500, 0):
        _, warning = cli("container", "create", "--name", "weight",
                         f"--blkio-weight={weight}", *service)
        if (weight_warning in warning) != (weight != 0):
            raise RuntimeError(("unexpected create warning", weight, warning))
        cli("start", "weight")
        actual, _ = cli("inspect", "-f", "{{.HostConfig.BlkioWeight}}", "weight")
        if actual != b"0\n":
            raise RuntimeError(("unexpected effective weight", actual))
        cli("exec", "weight", "check", "cpu")
        cli("stop", "-t", "0", "weight")
        cli("rm", "weight")
    print("Verified block IO weight create warning, effective inspect value and cleanup")


def resource_runs(docker, env, stage, live):
    def cli(*args, status=0):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=25)
        if result.returncode != status:
            raise RuntimeError(result)
        return result.stdout, result.stderr

    service = ("alpine", "sleep", "60") if live else ("wick-test", "service")
    for option in ("--cpu-shares=256", "--cpus=2"):
        _, error = cli("run", "-d", option, *service, status=125)
        if b"unsupported limits" not in error or (Path(stage) / "launch").exists():
            raise RuntimeError(("unverified rejection", option, error))
    cli("run", "-d", "--name", "svc", "--memory=16m", "--pids-limit=2", "--cpus=0.1",
        *service)
    fmt = "{{.HostConfig.Memory}} {{.HostConfig.PidsLimit}} {{.HostConfig.NanoCpus}}"
    actual, _ = cli("inspect", "-f", fmt, "svc")
    if actual != b"16777216 2 100000000\n":
        raise RuntimeError(actual)
    if live:
        cli("exec", "svc", "true")
        cli("exec", "svc", "awk", "BEGIN {for (i=0;i<500000;i++) a[i]=i}", status=137)
        cli("exec", "svc", "true")
    else:
        started = time.monotonic()
        cli("exec", "svc", "check", "cpu")
        elapsed = time.monotonic() - started
        print("80 ms CPU at 10% quota, elapsed seconds", elapsed)
        if elapsed < 0.4:
            raise RuntimeError("missing CPU throttle")
        cli("exec", "svc", "check", "pressure", status=137)
        cli("exec", "svc", "check", "pids")
    cli("stop", "-t", "0", "svc")
    cli("rm", "svc")
    cli("run", "-d", "--name", "svc", "--pids-limit=1", *service)
    _, error = cli("exec", "svc", "true" if live else "check", status=126)
    if b"ProcessLimit" not in error:
        raise RuntimeError(("exec bypassed PID budget", error))
    cli("stop", "-t", "0", "svc")
    cli("rm", "svc")


def exec_runs(docker, env, stage, live):
    def cli(*args, status=0):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=25)
        if result.returncode != status:
            raise RuntimeError(result)
        return result.stdout, result.stderr

    for generation in ("one", "two"):
        service = ("wick-test", "service")
        if live:
            service = ("alpine", "sh", "-c", "echo ready; exec sleep 60")
        cli("run", "-d", "--name", "svc", *service)
        if live:
            script = ('kill -0 1 && test "$$" != 1 && test "$(id -u)" = 65534 || exit 19; '
                      'pwd; printf "%s" "$VALUE" > marker; printf "error" >&2; exit 17')
            streams = cli("exec", "-w", "/tmp", "-e", f"VALUE={generation}", "svc",
                          "sh", "-c", script, status=17)
            if streams != (b"/tmp\n", b"error"):
                raise RuntimeError(streams)
            if cli("exec", "svc", "cat", "/tmp/marker") != (generation.encode(), b""):
                raise RuntimeError("missing exec write")
            cli("exec", "svc", "/missing", status=127)
            expected = (b"ready\n", b"")
        else:
            streams = cli("exec", "svc", "check", "exec", status=9)
            if streams != (b"written\x00\n", b"diagnostic"):
                raise RuntimeError(streams)
            expected = (b"service started\nsecond line\n", b"diagnostic\n")
        if cli("logs", "svc") != expected:
            raise RuntimeError("exec polluted service logs")
        if list(Path(stage).glob("exec-*")):
            raise RuntimeError("leaked exec record")
        if live and generation == "one":
            # Exec output is independent of the service log quota.
            output = cli("exec", "svc", "sh", "-c", "printf '%05000d' 0", status=125)
            if output != (b"0" * 4096, b""):
                raise RuntimeError(("exec output cap", len(output[0]), output[1][:100]))
            if cli("exec", "svc", "echo", "ok") != (b"ok\n", b""):
                raise RuntimeError("exec did not recover from overflow")
            # Closing Docker must not retry or cancel a command with side effects.
            script = "echo busy; sleep 1; echo once >> /tmp/proof; echo gone"
            with subprocess.Popen([docker, "exec", "svc", "sh", "-c", script],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as lost:
                try:
                    ready = select.select([lost.stdout], [], [], 5)[0]
                    if not ready or lost.stdout.readline() != b"busy\n":
                        raise RuntimeError("missing exec before disconnect")
                finally:
                    if lost.poll() is None:
                        lost.kill()
            for _ in range(100):
                if not list(Path(stage).glob("exec-*")):
                    break
                time.sleep(0.05)
            if cli("exec", "svc", "cat", "/tmp/proof") != (b"once\n", b""):
                raise RuntimeError("lost or replayed exec after disconnect")
        if live and generation == "two":
            with subprocess.Popen([docker, "exec", "svc", "sh", "-c", "echo busy; exec sleep 30"],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as pending:
                try:
                    ready = select.select([pending.stdout], [], [], 5)[0]
                    if not ready or pending.stdout.readline() != b"busy\n":
                        raise RuntimeError("missing live exec stream")
                    rejected = subprocess.run([docker, "exec", "svc", "echo", "overlap"],
                                              env=env, capture_output=True, timeout=5)
                    if rejected.returncode == 0 or b"exec unavailable" not in rejected.stderr:
                        raise RuntimeError(rejected)
                    cli("stop", "-t", "0", "svc")
                    if pending.wait(timeout=5) not in (125, 137):
                        raise RuntimeError("exec survived stop")
                finally:
                    if pending.poll() is None:
                        pending.kill()
        else:
            cli("stop", "-t", "0", "svc")
        if list(Path(stage).glob("exec-*")):
            raise RuntimeError("stop leaked exec record")
        cli("rm", "svc")


def pair_service(cli, port, mapping):
    def front():
        cli("run", "-d", "--network", "wick", "--name", "web", "-p", mapping, "alpine",
            "sh", "-ec", "while :; do nc -l -p 8080 -e nc db 8080; done")
        if cli("port", "web", "8080/tcp") != f"127.0.0.1:{port}\n".encode():
            raise RuntimeError("wrong publication")

    def backend(write):
        setup = "echo kept >/data/value; " if write else ""
        serve = ("while :; do { printf 'HTTP/1.0 200 OK\\r\\nContent-Length: 5\\r\\n\\r\\n'; "
                 "cat /data/value; } | nc -l -p 8080 >/dev/null; done")
        cli("run", "-d", "--network", "wick", "--name", "db", "-v",
            "records:/data" + ("" if write else ":ro"), "alpine", "sh", "-ec", setup + serve)
        # Detached start can return before the backend shell writes the file.
        if write:
            cli("exec", "db", "sh", "-ec",
                "for i in $(seq 1 100); do test -s /data/value && exit 0; sleep 0.02; done; exit 1")
        if cli("port", "db") or cli("exec", "db", "cat", "/data/value") != b"kept\n":
            raise RuntimeError("private service volume or port mismatch")

    def fetch():
        for _ in range(10):
            client = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
            try:
                client.request("GET", "/")
                response = client.getresponse()
                body = response.read(128)
                if response.status != 200 or body != b"kept\n":
                    raise RuntimeError((response.status, body))
                return
            except (OSError, http.client.HTTPException):
                time.sleep(0.05)
            finally:
                client.close()
        raise RuntimeError(("pair HTTP failed", cli("logs", "web"), cli("logs", "db")))

    def remove(name):
        cli("stop", "-t", "0", name)
        cli("rm", name)

    if cli("volume", "ls", "-q") != b"persist\n":
        raise RuntimeError("pair lost disk inventory")
    front()
    cli("run", "-d", "--network", "wick", "--name", "conflict", "-p", mapping,
        "alpine", "sleep", "60", success=False)
    backend(True)
    fetch()
    cli("volume", "rm", "records", success=False)
    remove("db")
    backend(False)
    fetch()
    remove("web")
    with socket.socket() as check:
        check.settimeout(1)
        if check.connect_ex(("127.0.0.1", port)) == 0:
            raise RuntimeError("published listener survived stop")
    front()
    fetch()
    remove("web")
    remove("db")
    cli("volume", "rm", "records")
    # Swap the published slot, then leave a live listener for shutdown.
    backend(True)
    front()
    fetch()
    remove("web")
    remove("db")
    cli("volume", "rm", "records")
    front()
    print("verified pair HTTP, private backend replacement, volume and listener reuse", flush=True)
    return port


def network_runs(docker, env, mode):
    def cli(*args, success=True):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=30)
        if (result.returncode == 0) != success:
            raise RuntimeError(result)
        if args[0] == "logs":
            return result.stdout + result.stderr
        return result.stdout

    if mode == "--egress":
        for isolated in (False, True):
            script = ("! nslookup example.com 10.73.0.3 && echo isolated" if isolated else
                      "nslookup example.com && wget -T 5 -O /tmp/result http://example.com/ && test -s /tmp/result")
            flags = ["--network", "none"] if isolated else []
            cli("run", "-d", "--name", "net", *flags, "alpine", "sh", "-c", script)
            status = cli("wait", "net")
            logs = cli("logs", "net")
            print("network", status, logs, flush=True)
            marker = b"Network unreachable" if isolated else b"example.com"
            if status != b"0\n" or marker not in logs:
                raise RuntimeError("network probe failed")
            cli("rm", "net")
        return

    with socket.socket() as reserve:
        reserve.bind(("127.0.0.1", 0))
        port = reserve.getsockname()[1]
        mapping = f"127.0.0.1:{port}:8080"
        if mode == "--port-conflict":
            reserve.listen(1)
            cli("run", "-d", "--name", "web", "-p", mapping, "alpine", "sleep", "10",
                success=False)
            if cli("ps", "-aq"):
                raise RuntimeError("failed start retained a container")
    if mode == "--pair-service":
        return pair_service(cli, port, mapping)
    generations = ("retry",) if mode == "--port-conflict" else ("first", "second")
    if mode == "--serve-service":
        generations = [str(index) for index in range(12)]
    for generation in generations:
        script = (f"while :; do printf 'HTTP/1.0 200 OK\\r\\nContent-Length: {len(generation)+1}"
                  f"\\r\\n\\r\\n{generation}\\n' | nc -l -p 8080 || exit 1; done")
        mounts = []
        expected_body = (generation + "\n").encode()
        if mode in ("--volumes-service", "--serve-service"):
            mounts = ["-v", "persist:/data:ro", "--pids-limit=12", "--memory=32m", "--cpus=0.5"]
            expected_body = b"from-wick\n"
            script = ("echo serving; while :; do "
                      "{ printf 'HTTP/1.0 200 OK\\r\\nContent-Length: 10\\r\\n\\r\\n'; "
                      "cat /data/value; } | nc -l -p 8080 || exit 1; done")
        cli("run", "-d", "--name", "web", "-p", mapping, *mounts, "alpine", "sh", "-c", script)
        if mode == "--serve-service" and generation == "0":
            print("holding published service beyond the probe alarm", flush=True)
            time.sleep(125)
        reported = cli("port", "web", "8080/tcp")
        if reported != f"127.0.0.1:{port}\n".encode():
            raise RuntimeError(("wrong published address", reported))
        for _ in range(20):
            client = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
            try:
                client.request("GET", "/")
                response = client.getresponse()
                body = response.read(128)
                if response.status != 200 or body != expected_body:
                    raise RuntimeError((response.status, body))
                print("HTTP", response.status, body, flush=True)
                break
            except OSError as err:
                if cli("inspect", "-f", "{{.State.Running}}", "web") != b"true\n":
                    raise RuntimeError(("service exited", cli("logs", "web"))) from err
                time.sleep(0.05)
            finally:
                client.close()
        else:
            raise RuntimeError("HTTP service unavailable")
        # Resolve the service over guest loopback from an exec child.
        url = "http://127.0.0.1:8080/"
        if mounts:
            name = cli("inspect", "-f", "{{(index .Mounts 0).Name}}", "web")
            logs = cli("logs", "web")
            quota = cli("inspect", "-f", "{{.HostConfig.NanoCpus}}", "web")
            if quota != b"500000000\n":
                raise RuntimeError(("missing service limit", quota))
            if name != b"persist\n" or b"serving\n" not in logs:
                raise RuntimeError(("missing volume or service logs", name, logs))
        if cli("exec", "web", "wget", "-qO-", url) != expected_body:
            raise RuntimeError("exec could not reach the running service")
        with socket.create_connection(("127.0.0.1", port), timeout=2) as pending:
            pending.sendall(b"GET / HTTP/1.0")
            cli("stop", "-t", "0", "web")
        with socket.socket() as check:
            check.settimeout(1)
            if check.connect_ex(("127.0.0.1", port)) == 0:
                raise RuntimeError("listener survived stop")
        cli("rm", "web")


def run(probe, image, *options):
    program = None
    if image == "--image-test":
        staging, program, image, *options = options
    if program and len(options) == 3 and options[0] in ("--capacity", "--capacity-burst"):
        import capacity_bench, parity_bench
        count = int(options[1])
        if not 1 <= count <= 1000:
            raise ValueError("expected 1 to 1000 slots")
        return parity_bench.wick(probe, staging, image, "pair", options[2], slots=count,
                                 runner=lambda bench: capacity_bench.run(bench, count, options[0] == "--capacity-burst"))
    if program and len(options) == 5 and options[0] == "--developer":
        import developer_bench
        return developer_bench.wick(probe, staging, image, *options[1:])
    if program and len(options) == 3 and options[0] in ("--bind-delay", "--bind-staged"):
        import parity_bench
        if options[0] == "--bind-delay":
            return parity_bench.wick(probe, staging, image, "pair", *options[1:],
                                     runner=parity_bench.bind_delay)
        return parity_bench.wick(probe, staging, image, "serve", *options[1:],
                                 runner=parity_bench.bind_read, staged=True)
    if program and len(options) == 3 and options[0] in ("--bind-publication", "--bind-discovery"):
        import parity_bench
        return parity_bench.publications(probe, staging, image, *options[1:],
                                         discover=options[0] == "--bind-discovery")
    if program and len(options) == 4 and options[0] == "--bind-flow":
        import parity_bench
        return parity_bench.flow(probe, staging, image, *options[1:])
    if program and len(options) == 4 and options[0] == "--bind-race":
        import parity_bench
        return parity_bench.race(probe, staging, program, image, *options[1:])
    if program and len(options) == 4 and options[0] == "--bind-pipeline":
        import parity_bench
        return parity_bench.pipeline(probe, staging, image, program, *options[1:])
    if program and len(options) == 4 and options[0] == "--bind-sizes":
        import parity_bench
        return parity_bench.sizes(probe, staging, image, program, *options[1:])
    if program and len(options) == 3 and options[0] == "--pull-warm":
        import parity_bench
        return parity_bench.wick(probe, staging, image, "serve", *options[1:],
                                 runner=parity_bench.pull_warm, after_shutdown=parity_bench.check_warm_pull)
    if program and len(options) == 3 and options[0] == "--bind-refill":
        import parity_bench
        return parity_bench.wick(probe, staging, image, "serve", *options[1:],
                                 runner=lambda bench: parity_bench.bind_refill(bench, program),
                                 after_shutdown=parity_bench.record_refill)
    if program and len(options) == 4 and options[0] == "--bind-copy":
        import parity_bench
        method = options[1]
        if method not in ("read", "sendfile", "vector", "live-read", "live-sendfile", "live-pages-sendfile"):
            raise ValueError("unknown bind copy method")
        return parity_bench.wick(probe, staging, image, "serve", *options[2:],
                                 runner=lambda bench: parity_bench.bind_copy(bench, program, method),
                                 cache_probe=not method.startswith("live-"),
                                 small_reads=method == "live-pages-sendfile",
                                 after_shutdown=parity_bench.record_copy,
                                 place_reads=method == "vector")
    if program and len(options) == 3 and options[0] == "--bind-writable":
        import parity_bench
        return parity_bench.wick(probe, staging, image, "serve", *options[1:],
                                 runner=parity_bench.bind_writable, prime=True,
                                 after_shutdown=parity_bench.check_writable_cache)
    if program and len(options) == 3 and options[0] in (
            "--bind-read", "--bind-cache", "--bind-primed", "--bind-vector", "--bind-auto",
            "--bind-snapshot", "--bind-snapshot-warm", "--bind-snapshot-many", "--bind-snapshot-plain",
            "--bind-balanced", "--bind-balanced-loss", "--bind-managed", "--bind-generation", "--bind-delayed", "--bind-loss", "--bind-unbounded",
            "--bind-fence", "--bind-stalled", "--bind-demand", "--bind-demand-loss"):
        import parity_bench
        policy = options[0].removeprefix("--bind-")
        snapshot = policy if policy.startswith("snapshot") else None
        generation = None if snapshot or policy in ("read", "cache", "primed", "vector", "auto") else policy
        return parity_bench.wick(probe, staging, image, "serve", *options[1:],
                                 runner=parity_bench.bind_read, cache_probe=policy != "read",
                                 prime=policy not in ("read", "cache"),
                                 place_reads=policy == "vector", snapshot=snapshot,
                                 auto_invalidate=policy == "auto" or generation is not None,
                                 generation=generation)
    if program and len(options) in (3, 4) and options[0] == "--lifecycle":
        import lifecycle_bench
        return lifecycle_bench.run(probe, staging, image, *options[1:])
    if program and len(options) == 2 and options[0] == "--stream-bench":
        import attach_bench, parity_bench
        return parity_bench.wick(probe, staging, image, "pair", options[1],
                                runner=attach_bench.run, slots=20)
    if program and len(options) == 1 and options[0] == "--streams":
        import attach_test, parity_bench
        with tempfile.TemporaryDirectory() as tmp:
            return parity_bench.wick(probe, staging, image, "pair", Path(tmp) / "check.jsonl",
                                     runner=attach_test.run)
    if program and len(options) == 2 and options[0] in ("--compose-health", "--compose-replicas", "--compose-ports"):
        import parity_bench

        def check(bench):
            image_name = "busybox" if options[0] == "--compose-ports" else "alpine"
            bench.cli("pull", "-q", image_name, timeout=120)
            suites = ("health_test.py", "lifecycle_test.py")
            if options[0] == "--compose-replicas":
                suites = ("replicas_test.py",)
            elif options[0] == "--compose-ports":
                suites = ("ports_test.py",)
            for suite in suites:
                script = Path(__file__).resolve().parents[1] / "compose" / suite
                subprocess.run([sys.executable, "-B", script, bench.path, "--wick", options[1]],
                               env=bench.env, check=True, timeout=180)
            if options[0] == "--compose-replicas":
                output = os.pread(bench.log_fd, 2 * 1024 * 1024, 0)
                assert output.count(b"prepared base slot=") == 1, "expected a shared image base"

        with tempfile.TemporaryDirectory() as tmp:
            return parity_bench.wick(probe, staging, image, "pair", Path(tmp) / "check.jsonl",
                                     runner=check, slots=5)
    if program and len(options) == 2 and options[0] == "--image-compat":
        import image_compat, parity_bench
        def compatibility(bench):
            return image_compat.run(bench, program)
        return parity_bench.wick(probe, staging, image, "pair", options[1], runner=compatibility)
    if program and len(options) in (3, 4) and options[0] == "--parity":
        import parity_bench
        return parity_bench.wick(probe, staging, image, *options[1:])
    if program and len(options) == 3 and options[0] == "--architecture":
        import architecture_bench
        return architecture_bench.wick(probe, staging, image, program, *options[1:])
    if program and len(options) == 2 and options[0] in (
            "--workspace-transport", "--workspace-transport-large"):
        import disk_test
        for mode in ("files", "bundle", "shared"):
            disk_test.run(probe, staging, image, options[1], options[0].endswith("-large"),
                          watcher=program, transport=mode)
        return
    if program and len(options) == 2 and options[0] == "--workspace-writeback":
        import writeback_test
        return writeback_test.run(probe, staging, image, options[1])
    if program and len(options) == 2 and options[0] in (
            "--workspace-continuous", "--workspace-continuous-large"):
        import disk_test
        return disk_test.run(probe, staging, image, options[1],
                             options[0].endswith("-large"), program)
    if program and len(options) == 2 and options[0] in ("--workspace-disk", "--workspace-disk-large"):
        import disk_test
        return disk_test.run(probe, staging, image, options[1], options[0].endswith("-large"))
    volume_modes = ("--volumes", "--volumes-pull", "--volumes-service", "--serve-service", "--pair-service")
    if program and len(options) == 2 and options[0] in volume_modes:
        import volume_test
        service = network_runs if options[0].endswith("-service") else None
        return volume_test.run(probe, staging, program, image, options[1],
                               options[0] != "--volumes", service, options[0])
    tools = None
    if options and options[0] in ("--project-dev", "--workspace", "--native-dev"):
        if not program or len(options) != 2:
            raise ValueError("expected one ARM64 tools directory")
        tools = Path(options[1]).resolve(strict=True)
        options = options[:1]
    modes = set(options) - {"--connected"}
    if len(modes) > 1:
        raise ValueError(options)
    mode = next(iter(modes), None)
    if not program and mode not in (None, "--pull"):
        raise ValueError("this check requires the image test")
    networking = mode in ("--publish", "--egress", "--port-conflict")
    executing = mode in ("--exec", "--exec-pull")
    resources = mode in ("--resources", "--resources-pull")
    qualification = mode in ("--workspace-recovery", "--workspace-idle", "--workspace-scale",
                             "--workspace-watched", "--workspace-bulk")
    native = qualification or mode in ("--native-workspace", "--native-pair", "--native-dev")
    project = native or tools is not None or mode in ("--project", "--project-ro")
    pair = qualification or mode in ("--pair", "--pair-idle", "--native-pair")
    serving = project or pair or mode in ("--serve", "--serve-idle", "--serve-pull")
    detached = serving or executing or networking or resources or mode in (
        "--blkio-weight", "--detached", "--detached-pull", "--detached-limits", "--policy")
    if detached and "--connected" in options:
        raise ValueError("detached clients require a named socket")
    cases = () if detached else commands(program, mode)
    live_pull = mode == "--pair" or project or networking or mode in ("--serve-pull", "--resources-pull", "--pull", "--detached-pull", "--exec-pull")
    disconnect = mode == "--disconnect"
    docker = shutil.which("docker")
    if not docker:
        raise RuntimeError("install Docker CLI 29.10.2")
    print(subprocess.check_output([docker, "--version"], text=True, timeout=5).strip())
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(dir="/private/tmp")))
        env = dict(PATH=os.environ["PATH"], HOME=str(root), DOCKER_CONFIG=str(root / "config"))
        args = [probe, image]
        if program:
            stage = stack.enter_context(tempfile.TemporaryDirectory(dir=staging))
            args.insert(1, stage)
        fds = []
        if "--connected" in options:
            servers, workers = connected(stack, root, env)
            fds = [s.fileno() for s in servers]
            args.append("clients=" + ",".join(map(str, fds)))
        if live_pull or program:
            store = root / "images"
            store.mkdir(mode=0o700)
            if serving:
                args.append("pair" if pair else "serve")
            if disconnect:
                args.append("lose-exit")
            if project or mode == "--pair":
                work = root / "project"
                work.mkdir()
                access = "ro" if mode == "--project-ro" or tools else "rw"
                if mode == "--workspace-bulk":
                    args.append("workspace-bulk")
                if mode == "--workspace-watched":
                    args.append("workspace-watches=4704")
                args.append(f"workspace-ro={work}" if native else f"project-{access}={work}")
            args.append(f"store={store}")
            if program and not live_pull:
                import image_fixture
                image_fixture.seed(store, program)
        # Drain boot logs concurrently during replacement, even while Docker waits.
        reader = stack.enter_context(ThreadPoolExecutor(max_workers=1))
        vm = stack.enter_context(subprocess.Popen(args, pass_fds=fds, stdout=subprocess.PIPE,
                                                  stderr=subprocess.STDOUT, text=True))
        stack.callback(vm.kill)
        if fds:
            for server in servers:
                server.close()
        lines = []
        for line in vm.stdout:
            lines.append(line)
            if "DOCKER_HOST=" in line:
                env["DOCKER_HOST"] = line.split("DOCKER_HOST=")[1].strip()
                break
            if fds and "Run /init" in line:
                break
        else:
            raise RuntimeError("".join(lines[-10:]))
        output = reader.submit(vm.stdout.read, 1024 * 1024)
        if detached:
            try:
                if project:
                    import project_test
                    if qualification:
                        import replica_test
                        replica_test.run(docker, env, work, Path(stage), vm.pid, mode)
                    elif native and not tools:
                        project_test.native(docker, env, work, pair)
                    else:
                        project_test.run(docker, env, work, not native and access == "rw", tools,
                                         program if mode == "--workspace" else None)
                    vm.terminate()
                elif serving:
                    import serve_test
                    serve_test.run(vm, docker, env, stage, mode)
                elif mode == "--policy":
                    policy_runs(docker, env, stage)
                elif mode == "--blkio-weight":
                    blkio_weight_runs(docker, env, stage)
                elif resources:
                    resource_runs(docker, env, stage, live_pull)
                elif executing:
                    exec_runs(docker, env, stage, live_pull)
                elif networking:
                    network_runs(docker, env, mode)
                else:
                    detached_runs(docker, env, stage, live_pull, mode == "--detached-limits")
            except Exception:
                vm.kill()
                print(output.result(timeout=5)[-2000:])
                raise
        if live_pull and not program:
            pulled = subprocess.run([docker, "pull", "alpine"], env=env,
                                    capture_output=True, timeout=25)
            print(pulled, flush=True)
        for index, (image_args, expected) in enumerate(cases):
            started = time.monotonic_ns()
            result = subprocess.run([docker, "run", "--rm", *image_args], env=env,
                                    capture_output=True, timeout=25)
            elapsed = time.monotonic_ns() - started
            print(result, "cli_ns", elapsed, flush=True)
            if program and live_pull and index == 0 and result.returncode == 0:
                digest = (store / "ref-alpine@latest").read_bytes()
                if not re.fullmatch(rb"sha256:[0-9a-f]{64}", digest):
                    raise RuntimeError("invalid Alpine manifest digest")
                # Docker CLI 29.10.2 reports the implicit pull on stderr.
                progress = b"Unable to find image 'alpine:latest' locally\nDigest: " + digest + b"\n"
                expected = (0, b"hello from wisp\n", progress)
            if expected is None:
                if result.returncode != 125 or b"No image store configured" not in result.stderr:
                    raise RuntimeError("expected a missing image followed by a pull attempt")
            elif (result.returncode, result.stdout, result.stderr) != expected:
                vm.kill()
                print(output.result(timeout=5)[-1500:])
                raise RuntimeError(("unexpected command output", expected))
            if program and (Path(stage) / "launch").exists():
                raise RuntimeError("stale launch file")
        vm.wait(timeout=15)
        tail = output.result(timeout=5)
        transcript = "".join(lines) + tail
        boots = re.findall(r"Linux version (\S+)", transcript)
        if len(boots) != (2 if disconnect else 1):
            raise RuntimeError(("unexpected guest boot count", boots))
        if disconnect and transcript.count("Wick guest lost after run 1") != 1:
            raise RuntimeError("missing guest loss")
        print("guest kernels", boots)
        if program:
            ref = "alpine" if live_pull else "wick-test"
            print("image", (store / f"ref-{ref}@latest").read_text())
        if fds:
            for worker in workers:
                worker.result(timeout=3)
        print("\n".join(line for line in tail.splitlines() if line.startswith("info:")))
        requests = re.findall(r"info: Wick ([A-Z]+ /.+)", transcript)
        if mode in ("--workspace-scale", "--workspace-watched", "--workspace-bulk"):
            replica_test.verify_scale(transcript, mode)
        if detached:
            if serving:
                if list(Path(stage).iterdir()) or Path(env["DOCKER_HOST"][7:]).exists():
                    raise RuntimeError("shutdown leaked socket or staged data")
            if vm.returncode or "VM resources released" not in tail or (not serving and "/attach" in tail):
                raise RuntimeError("detached VM failed")
            return
        pull = "POST /images/create?fromImage=docker.io%2Flibrary%2Falpine&tag=latest"
        expected = [pull] if live_pull else ["POST /containers/create", pull]
        if program:
            expected = ["POST /containers/create", pull] if live_pull else []
        for number in (1, 2):
            path = f"POST /containers/{number:064d}"
            expected.extend(["POST /containers/create",
                             path + "/attach?stderr=1&stdout=1&stream=1",
                             path + "/wait?condition=removed", path + "/start"])
        if "HEAD /_ping" not in requests or [r for r in requests if r != "HEAD /_ping"] != expected:
            raise RuntimeError(("unexpected Docker API sequence", requests))
        if vm.returncode or "VM resources released" not in tail:
            raise RuntimeError("VM failed")
        if live_pull and not program:
            pulled.check_returncode()
            digest = (store / "ref-alpine@latest").read_bytes()
            if not re.fullmatch(rb"sha256:[0-9a-f]{64}", digest) or digest not in pulled.stdout:
                raise RuntimeError("Docker output does not match the published manifest")


if __name__ == "__main__":
    if Path(__file__).name == "ssh":
        dial()
    else:
        run(*sys.argv[1:])
