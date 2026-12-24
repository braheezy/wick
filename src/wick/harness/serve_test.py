"""Long-lived named-socket sessions. Each case owns one disposable VM."""
from contextlib import contextmanager, ExitStack
from pathlib import Path
import http.client
import json
import select
import signal
import socket
import subprocess
import time


def run(vm, docker, env, stage, mode):
    path = env["DOCKER_HOST"].removeprefix("unix://")

    def cli(*args):
        return subprocess.check_output([docker, *args], env=env, timeout=25)

    def request(method, route, status, body=None):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(path)
            data = json.dumps(body).encode() if body else b""
            head = (f"{method} {route} HTTP/1.1\r\nHost: wick\r\n"
                    f"Content-Length: {len(data)}\r\n\r\n")
            sock.sendall(head.encode() + data)
            with http.client.HTTPResponse(sock) as response:
                response.begin()
                payload = response.read()
                if response.status != status:
                    raise RuntimeError((route, status, response.status, payload))
                return payload

    if mode == "--pair":
        return pair(cli, request, docker, env, Path(env["HOME"]) / "project")

    if mode == "--pair-idle":
        with socket.socket(socket.AF_UNIX) as slow:
            slow.connect(path)
            slow.sendall(b"GET /_ping HTTP/1.1\r\n")
            request("GET", "/_ping", 200)
            vm.send_signal(signal.SIGINT)
            vm.wait(timeout=5)
        print("verified signal shutdown during partial request", flush=True)
        return

    if mode == "--serve-idle":
        cli("ps")
        time.sleep(16)
        cli("ps")
        with socket.socket(socket.AF_UNIX) as slow:
            slow.connect(path)
            slow.sendall(b"GET /_ping HTTP/1.1\r\n")
            time.sleep(0.1)
            vm.send_signal(signal.SIGINT)
            vm.wait(timeout=5)
        return

    live = mode == "--serve-pull"
    if live:
        service = ("alpine", "sleep", "60")
        foreground = ("alpine", "echo", "ok")
        command = ("echo", "restricted")
    else:
        service = ("wick-test", "service")
        foreground = ("wick-test", "ok")
        command = ("check", "policy")
    # A lost create client must not permanently occupy the only slot.
    orphan = cli("create", "--name", "svc", *service).decode().strip()
    if cli("inspect", "-f", "{{.State.Status}}", orphan[:12]) != b"created\n":
        raise RuntimeError("created container not visible")
    cli("rm", orphan[:12])
    # The slot keeps one verified read-only archive until shutdown.
    archive = Path(stage) / "wick-base"
    baseline = archive.stat()
    if baseline.st_mode & 0o222 or list(Path(stage).iterdir()) != [archive] or cli("ps", "-aq"):
        raise RuntimeError("abandoned create retained state")
    if not live:
        # Damage the final layer after host verification. The guest must
        # reject it, then rebuild from scratch after the layer is restored.
        payload = archive.read_bytes()
        archive.chmod(0o600)
        try:
            archive.write_bytes(payload[:-1] + bytes([payload[-1] ^ 1]))
            bad = subprocess.run([docker, "run", "--rm", *foreground], env=env,
                                 capture_output=True, timeout=10)
            if bad.returncode != 126 or b"DiffMismatch" not in bad.stderr:
                raise RuntimeError(("damaged layer accepted", bad))
        finally:
            archive.write_bytes(payload)
            archive.chmod(0o400)
    ids = set()
    stale = None
    for index in range(21):
        if index % 3 == 1:
            if cli("run", "--rm", *foreground) != b"ok\n":
                raise RuntimeError("foreground output")
        else:
            # The service fixture deliberately rejects a previous run's marker.
            # Use the repeatable policy probe for the in-place restart.
            target = ("wick-test", "guard-policy") if index == 0 and not live else service
            key = cli("run", "-d", "--name", "svc", "--pids-limit=8", *target).decode().strip()
            if len(key) != 64 or key in ids or cli("ps", "--no-trunc", "-q").decode().strip() != key:
                raise RuntimeError(("container identity", key))
            ids.add(key)
            if cli("inspect", "-f", "{{.Id}}", key[:12]).decode().strip() != key:
                raise RuntimeError("wrong short ID")
            if cli("exec", "svc", *command) != b"restricted\n":
                raise RuntimeError("exec output")
            if index == 0:
                cli("pause", "svc")
                cli("unpause", "svc")
                cli("restart", "-t", "0", "svc")
                if cli("exec", "svc", *command) != b"restricted\n":
                    raise RuntimeError("serial restart exec")
                data = {"Cmd": command, "AttachStdout": True, "AttachStderr": True}
                token = json.loads(request("POST", f"/containers/{key}/exec", 201, data))["Id"]
                stale = key, token
                if not live:
                    for _ in range(260):
                        if cli("exec", "svc", *command) != b"restricted\n":
                            raise RuntimeError("exec wrap")
                    request("GET", f"/exec/{token}/json", 404)
                    print("verified exec serial reuse", flush=True)
            elif index % 9 == 0:
                old, token = stale
                request("POST", f"/containers/{old}/kill", 404)
                request("POST", f"/containers/{old[:12]}/kill", 404)
                request("GET", f"/exec/{token}/json", 404)
            cli("stop", "-t", "0", "svc")
            cli("rm", "svc")
        if list(Path(stage).iterdir()) != [archive] or archive.stat().st_ino != baseline.st_ino:
            raise RuntimeError("staging leaked across generations")
    print("verified 21 starts on one socket", flush=True)
    if live:
        import logs_test
        logs_test.run(cli, env, False)
        request("POST", "/wick/shutdown", 202)
        return
    cli("run", "-d", "--name", "svc", *service)
    with subprocess.Popen([docker, "exec", "svc", "check", "hold-exec"], env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            if not select.select([child.stdout], [], [], 5)[0] or child.stdout.readline() != b"busy\n":
                raise RuntimeError("exec never started")
            vm.terminate()
            vm.wait(timeout=6)
            if child.wait(timeout=2) not in (125, 137):
                raise RuntimeError(("exec termination", child.returncode, child.communicate()))
        finally:
            child.kill()


def check_busy_stats(cli, request):
    """Bracket fresh two-sample requests with independent cumulative readings."""
    path = "/v1.52/containers/limited/stats?stream=false"

    def snapshot():
        sample = json.loads(request("GET", path + "&one-shot=true", 200))
        return sample["cpu_stats"]["cpu_usage"]["total_usage"], time.monotonic_ns()

    percentages = []
    for _ in range(3):
        start_cpu, start = snapshot()
        sample = json.loads(request("GET", path, 200))
        end_cpu, end = snapshot()
        previous, current = sample["precpu_stats"], sample["cpu_stats"]
        before = previous["cpu_usage"]["total_usage"]
        after = current["cpu_usage"]["total_usage"]
        capacity = current["system_cpu_usage"] - previous["system_cpu_usage"]
        if (not start_cpu <= before <= after <= end_cpu or before == 0 or capacity <= 0
                or previous["online_cpus"] != current["online_cpus"]
                or not current["online_cpus"] or sample["pids_stats"]["current"] != 1
                or sample["memory_stats"]["usage"] <= 0):
            raise RuntimeError(("invalid paired stats", start_cpu, sample, end_cpu))
        # Keep load-dependent percentages diagnostic. A fresh cgroup can burst.
        reported = 100 * (after - before) * current["online_cpus"] / capacity
        bracket = 100 * (end_cpu - start_cpu) / (end - start)
        percentages.append((round(reported, 2), round(bracket, 2)))
    cpu = cli("stats", "--no-stream", "--format", "{{.CPUPerc}}", "limited")
    if not float(cpu.strip().removesuffix(b"%")) > 0:
        raise RuntimeError(("busy service reported no CPU", cpu))
    print("half-CPU (reported, bracket) and CLI", percentages, cpu.strip(), flush=True)


def lifecycle(cli, request):
    route = "/v1.52/containers/cycle"
    script = ("trap 'echo caught' USR1; trap 'echo term; exit 23' TERM; "
              "echo boot; while :; do sleep 0.05; done")
    key = cli("run", "-d", "--name", "cycle", "--network", "wick",
              "alpine", "sh", "-c", script).strip()

    def logs(expected):
        for _ in range(100):
            data = cli("logs", "cycle")
            if data == expected:
                return
            time.sleep(0.01)
        raise RuntimeError(("lifecycle logs", data, expected))

    logs(b"boot\n")
    cli("exec", "cycle", "sh", "-c", "echo saved >/tmp/marker")
    cli("pause", "cycle")
    state = json.loads(request("GET", route + "/json", 200))["State"]
    if not state["Paused"] or not state["Running"] or state["Status"] != "paused":
        raise RuntimeError(("paused inspect", state))
    request("POST", route + "/pause", 409)
    request("POST", route + "/exec", 409, {"Cmd": ["true"]})
    cli("exec", "alpha", "true")
    cli("unpause", "cycle")
    request("POST", route + "/unpause", 409)
    request("POST", route + "/kill?signal=33", 400)
    cli("kill", "--signal", "USR1", "cycle")
    logs(b"boot\ncaught\n")
    for seconds, expected in (("2", b"boot\ncaught\nterm\nboot\n"),
                              ("0", b"boot\ncaught\nterm\nboot\nboot\n")):
        try:
            cli("restart", "-t", seconds, "cycle")
        except subprocess.CalledProcessError:
            time.sleep(0.1)
            print("restart logs", cli("logs", "cycle"), flush=True)
            raise
        logs(expected)
        if cli("inspect", "-f", "{{.Id}}", "cycle").strip() != key:
            raise RuntimeError("restart replaced container")
        if cli("exec", "cycle", "cat", "/tmp/marker") != b"saved\n":
            raise RuntimeError("restart lost writable layer")
    cli("pause", "cycle")
    cli("stop", "-t", "2", "cycle")
    if cli("wait", "cycle") != b"23\n":
        raise RuntimeError("paused stop skipped TERM")
    cli("rm", "cycle")
    cli("run", "-d", "--name", "cycle", "--network", "wick", "--read-only",
        "--tmpfs", "/tmp", "alpine", "sleep", "60")
    cli("exec", "cycle", "touch", "/tmp/marker")
    cli("restart", "-t", "0", "cycle")
    cli("exec", "cycle", "sh", "-ec",
        "test ! -e /tmp/marker && touch /tmp/ok && grep -q ' / .*ro,' /proc/self/mounts")
    cli("rm", "-f", "cycle")
    print("verified freeze, peer progress, signals, restart and root mount policy", flush=True)


def pair(cli, request, docker, env, work):
    def start(name, *options):
        return cli("run", "-d", "--network", "wick", "--name", name, *options, "alpine", "sh", "-ec",
                   f"echo {name} >/tmp/name; echo {name}; "
                   f"while :; do printf 'HTTP/1.0 200 OK\\r\\nContent-Length: {len(name)+1}"
                   f"\\r\\n\\r\\n{name}\\n' | nc -l -p 8080 >/dev/null || exit 1; done").decode().strip()

    def fetch(source, target):
        # Docker start acknowledges dispatch before the shell runs nc.
        # Retry only a refused connection during that short listen race.
        for attempt in range(10):
            result = subprocess.run([docker, "exec", source, "wget", "-T", "2", "-qO-",
                                     f"http://{target}:8080/name"], env=env, capture_output=True, timeout=6)
            if result.returncode == 0:
                break
            if attempt == 9 or b"Connection refused" not in result.stderr:
                raise RuntimeError(("service fetch failed", source, target, result))
            time.sleep(0.02)
        data = result.stdout
        if data != f"{target}\n".encode():
            raise RuntimeError(("wrong service", source, target, data))

    def unreachable(source, target):
        result = subprocess.run([docker, "exec", source, "wget", "-T", "2", "-qO-",
                                 f"http://{target}:8080/name"], env=env, capture_output=True, timeout=6)
        if result.returncode != 1:
            raise RuntimeError(("unexpected connectivity", source, target, result))

    @contextmanager
    def busy(name):
        cmd = [docker, "exec", name, "sh", "-ec", "cat /tmp/name; exec sleep 60"]
        child = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if not select.select([child.stdout], [], [], 5)[0] or child.stdout.readline() != f"{name}\n".encode():
            child.kill()
            raise RuntimeError(("exec never started", name, child.communicate()))
        try:
            yield child
        finally:
            child.kill()
            child.communicate(timeout=5)

    def stopped(child):
        if child.wait(timeout=6) not in (125, 137):
            raise RuntimeError(("exec termination", child.returncode, child.communicate()))

    import logs_test
    logs_test.run(cli, env, False)
    source = work / "source"
    source.write_text("before")
    a = start("alpha", "--pids-limit=8", "--memory=32m", "-v", f"{work}:/src:ro")
    lifecycle(cli, request)
    # A slow HTTP reader must not stop another client or the guest ACK path.
    with socket.socket(socket.AF_UNIX) as slow:
        slow.settimeout(3)
        slow.connect(env["DOCKER_HOST"].removeprefix("unix://"))
        slow.sendall(b"GET /_ping HTTP/1.1\r\nHost: wick\r\n")
        request("GET", "/_ping", 200)
        if cli("exec", a, "echo", "ready") != b"ready\n":
            raise RuntimeError("exec blocked by an incomplete request")
        slow.sendall(b"\r\n")
        with http.client.HTTPResponse(slow) as response:
            response.begin()
            if response.status != 200:
                raise RuntimeError(("fragmented ping", response.status))
    with ExitStack() as stack:
        for _ in range(8):
            peer = stack.enter_context(socket.socket(socket.AF_UNIX))
            peer.settimeout(3)
            peer.connect(env["DOCKER_HOST"].removeprefix("unix://"))
            peer.sendall(b"GET /_ping HTTP/1.1\r\n")
        request("GET", "/_ping", 503)
        peer.sendall(b"Host: wick\r\n\r\n")
        with http.client.HTTPResponse(peer) as response:
            response.begin()
            if response.status != 200:
                raise RuntimeError(("client lost at capacity", response.status))
    print("verified partial requests, capacity and concurrent exec", flush=True)
    request("POST", "/v1.52/containers/create?name=alpha", 409, {"Image": "alpine"})
    request("POST", "/v1.52/containers/create?name=ALPHA", 409, {"Image": "alpine"})
    request("POST", "/v1.52/containers/create?name=bad_name", 400,
            {"Image": "alpine", "HostConfig": {"NetworkMode": "wick"}})
    cli("run", "-d", "--network", "none", "--name", "solo", "alpine", "sleep", "60")
    unreachable("solo", "10.74.0.2")
    stats = "/v1.52/containers/alpha/stats"
    request("GET", stats, 400)
    request("GET", stats + "?stream=false&stream=true", 400)
    sample = json.loads(request("GET", stats + "?one-shot=true&stream=false", 200))
    if (sample["id"] != a or sample["memory_stats"]["limit"] != 32 * 1024**2
            or sample["pids_stats"]["limit"] != 8 or sample["pids_stats"]["current"] < 1
            or sample["precpu_stats"]["system_cpu_usage"] != 0
            or sample["cpu_stats"]["cpu_usage"]["total_usage"] <= 0):
        raise RuntimeError(("bad service counters", sample))
    request("DELETE", "/v1.52/containers/solo", 409)
    request("DELETE", "/v1.52/containers/solo?force=0", 409)
    with socket.socket(socket.AF_UNIX) as pending:
        pending.settimeout(5)
        pending.connect(env["DOCKER_HOST"].removeprefix("unix://"))
        pending.sendall(b"GET /v1.52/containers/solo/stats?stream=false HTTP/1.1\r\nHost: wick\r\n\r\n")
        request("GET", "/v1.52/containers/solo/stats?stream=false", 409)
        cli("rm", "-f", "solo")
        with http.client.HTTPResponse(pending) as response:
            response.begin()
            if response.status != 409:
                raise RuntimeError(("stats survived exit", response.status))
    request("GET", "/v1.52/containers/solo/json", 404)
    cli("run", "-d", "--name", "limited", "--pids-limit=1", "--cpus=0.5", "alpine",
        "sh", "-c", "while :; do :; done")
    check_busy_stats(cli, request)
    print("verified pooled stats, limits, forced removal and stats cancellation", flush=True)
    denied = subprocess.run([docker, "exec", "limited", "true"], env=env, capture_output=True, timeout=5)
    if denied.returncode not in (125, 126):
        raise RuntimeError(("PID cap failed", denied))
    cli("exec", "alpha", "true")
    cli("kill", "limited")
    cli("rm", "limited")
    duplicate = {"Image": "alpine", "HostConfig": {"NetworkMode": "none",
                 "Binds": [f"{work}:/src"]}}
    orphan = json.loads(request("POST", "/v1.52/containers/create?name=other", 201, duplicate))["Id"]
    request("POST", f"/v1.52/containers/{orphan}/start", 409)
    request("DELETE", f"/v1.52/containers/{orphan}", 204)
    b = start("beta", "--pids-limit=6", "--cpus=0.5", "-w", "/tmp")
    if cli("exec", "beta", "pwd") != b"/tmp\n" or cli("exec", "alpha", "pwd") != b"/\n":
        raise RuntimeError("exec crossed launch records")
    fetch("alpha", "beta")
    fetch("beta", "alpha")
    if json.loads(cli("inspect", "alpha"))[0]["HostConfig"]["NetworkMode"] != "wick":
        raise RuntimeError("missing network mode")
    request("POST", "/v1.52/containers/create?name=overflow", 409, {"Image": "alpine"})
    if set(cli("ps", "-q").decode().splitlines()) != {a[:12], b[:12]}:
        raise RuntimeError("service list")
    for name in ("alpha", "beta"):
        if cli("exec", name, "cat", "/tmp/name") != f"{name}\n".encode():
            raise RuntimeError("service crossed roots")
        if cli("logs", name) != f"{name}\n".encode():
            raise RuntimeError("service log mismatch")
    cli("exec", "beta", "test", "!", "-e", "/src/source")
    if cli("exec", a[:12], "cat", "/src/source") != b"before":
        raise RuntimeError("missing bind")
    with busy("beta") as child:
        request("POST", "/v1.52/containers/beta/restart?t=0", 409)
        cli("pause", "beta")
        source.write_text("edited")
        if cli("exec", a, "cat", "/src/source") != b"edited":
            raise RuntimeError("sibling blocked edit")
        cli("unpause", "beta")
        cli("stop", "-t", "0", "beta")
        stopped(child)
    cli("rm", b)
    if cli("exec", "alpha", "cat", "/src/source") != b"edited":
        raise RuntimeError("sibling exit revoked live bind")
    print("verified concurrent exec, roots, logs, bind and capacity", flush=True)

    for turn in range(12):
        cmd = ("missing-program",) if turn == 0 else ("sh", "-c", f"exit {turn}")
        key = cli("run", "-d", "--network", "wick", "--name", "beta", "alpine", *cmd).decode().strip()
        if key == b:
            raise RuntimeError("stale identity")
        code = cli("wait", "beta")
        if code != (b"127\n" if turn == 0 else f"{turn}\n".encode()):
            raise RuntimeError(("exit mismatch", turn, code))
        cli("rm", key[:12])
        request("GET", f"/v1.52/containers/{key}/json", 404)
    unreachable("alpha", "beta")
    print("verified failed startup and repeated independent exits", flush=True)
    start("beta", "--pids-limit=8")
    cli("stop", "-t", "0", "alpha")
    cli("rm", a)
    if cli("exec", "beta", "cat", "/tmp/name") != b"beta\n":
        raise RuntimeError("sibling lost")
    start("gamma", "--pids-limit=8", "-v", f"{work}:/src")
    fetch("beta", "gamma")
    unreachable("beta", "alpha")
    fetch("gamma", "beta")
    print("verified isolated networking, bidirectional HTTP, DNS and slot reuse", flush=True)
    cli("exec", "gamma", "sh", "-ec", "echo guest >/src/source")
    if source.read_bytes() != b"guest\n":
        raise RuntimeError("replacement lost writable grant")
    with busy("beta") as left, busy("gamma") as right:
        request("POST", "/wick/shutdown", 202)
        stopped(left)
        stopped(right)
    print("verified shutdown with two live execs", flush=True)
