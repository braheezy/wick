"""Docker CLI 29.10.2 foreground integration. No credentials or existing daemon."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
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


def run(probe, image, *options):
    program = None
    if image == "--image-test":
        staging, program, image, *options = options
    if set(options) - {"--connected", "--pull", "--failures"}:
        raise ValueError(options)
    live_pull = "--pull" in options
    failures = "--failures" in options
    if failures and (not program or live_pull):
        raise ValueError("--failures requires the offline image test")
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
            args.append(f"store={store}")
            if program and not live_pull:
                import image_fixture
                image_fixture.seed(store, program)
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
        fixture = ["--network=none", "wick-fixture:latest"]
        if live_pull and not program:
            pulled = subprocess.run([docker, "pull", "alpine"], env=env,
                                    capture_output=True, timeout=25)
            print(pulled, flush=True)
        missing = ["alpine", "echo", "hello from wisp"]
        cases = (fixture, fixture) if live_pull else (missing, fixture, fixture)
        if program:
            cases = (missing, missing) if live_pull else (["wick-test"], ["wick-test", "override"])
        if failures:
            cases = (["wick-missing"], ["wick-test", "fail"])
        for image_args in cases:
            result = subprocess.run([docker, "run", "--rm", *image_args], env=env,
                                    capture_output=True, timeout=25)
            print(result, flush=True)
            if program:
                want = b"default" if len(image_args) == 1 else b"override"
                expected = (0, (b"hello from wisp" if live_pull else want) + b"\n", b"")
                if failures:
                    expected = ((127, b"", b"") if image_args[0] == "wick-missing"
                                else (9, b"", b"diagnostic\n"))
                if (result.returncode, result.stdout, result.stderr) != expected:
                    vm.kill()
                    print(vm.stdout.read()[-1500:])
                    raise RuntimeError("unexpected image command output")
            elif image_args[0] == "alpine":
                if result.returncode != 125 or b"No image store configured" not in result.stderr:
                    raise RuntimeError("expected a missing image followed by a pull attempt")
            elif (result.returncode, result.stdout, result.stderr) != (
                    7, b"wick stdout\n", b"wick stderr\n"):
                vm.kill()
                print(vm.stdout.read()[-1500:])
                raise RuntimeError("unexpected fixture output")
        tail, _ = vm.communicate(timeout=15)
        if fds:
            for worker in workers:
                worker.result(timeout=3)
        print(tail[-2000:])
        requests = re.findall(r"info: Wick ([A-Z]+ /.+)", tail)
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
        if program and (Path(stage) / "launch").exists():
            raise RuntimeError("stale launch file")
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
