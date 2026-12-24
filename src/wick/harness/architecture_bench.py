"""Warm architecture comparison. Only use with a disposable engine and test share."""
from concurrent.futures import ThreadPoolExecutor
import csv
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import resource
import secrets
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time

now = time.perf_counter_ns
WARMUPS = 3
SAMPLES = 30


def request(path, method, route, payload=None, upgrade=False, sent=None, version='1.52', raw=False):
    # Docker Engine v1.52 (v1.47 on Kiri). Use one Unix connection per operation. Read the
    # entire upgraded stream even when the expected command emits nothing.
    body = json.dumps(payload).encode() if payload is not None else b""
    connection = "Upgrade\r\nUpgrade: tcp" if upgrade else "close"
    header = (f"{method} /v{version}{route} HTTP/1.1\r\nHost: localhost\r\n"
              f"Connection: {connection}\r\nContent-Type: application/json\r\n"
              f"Content-Length: {len(body)}\r\n\r\n")
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(15)
        sock.connect(str(path))
        sock.sendall(header.encode() + body)
        if sent is not None:
            sent.set()
        with http.client.HTTPResponse(sock) as response:
            response.begin()
            data = (response.fp if response.status == 101 else response).read(65536)
            if response.status != 101 and not 200 <= response.status < 300:
                raise RuntimeError((route, response.status, data[:256]))
            if upgrade and data:
                raise RuntimeError(("unexpected exec output", data[:128]))
            if raw:
                return data
            return json.loads(data) if data else None


def measure(path, project, root, output, mode, extract=False, replica=False):
    version = "1.47" if mode == "kiri" else "1.52"
    prefix = "wb" + secrets.token_hex(5)
    holder = prefix + "hold"
    env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{path}",
               DOCKER_CONFIG=str(root / "docker"))

    def cli(*args):
        return subprocess.check_output(["docker", *args], env=env, timeout=30)

    def api(method, route, payload=None, upgrade=False):
        return request(path, method, route, payload, upgrade, version=version)

    def lifecycle(i, sent=None, image='alpine'):
        start = now()
        result = request(path, "POST", f"/containers/create?name={prefix}life{i}",
                         dict(Image=image, Cmd=["true"], HostConfig=dict(NetworkMode="none")),
                         sent=sent, version=version)
        created = now()
        base = "/containers/" + result["Id"]
        try:
            api("POST", base + "/start")
            started = now()
            code = api("POST", base + "/wait")["StatusCode"]
            waited = now()
        finally:
            api("DELETE", base + "?force=true")
        end = now()
        if code != 0:
            raise RuntimeError(("lifecycle", code))
        if sent is not None:
            return created
        return {"api.lifecycle": end-start, "create": created-start, "start": started-created,
                "wait": waited-started, "remove": end-waited}

    def execute(cmd=None):
        start = now()
        result = api("POST", f"/containers/{holder}/exec",
                     dict(Cmd=cmd or ["true"], AttachStdout=True, AttachStderr=True))
        created = now()
        base = "/exec/" + result["Id"]
        api("POST", base + "/start", dict(Detach=False, Tty=False), True)
        end = now()
        # Inspect outside the timer. A fast socket close alone is insufficient.
        for _ in range(100):
            status = api("GET", base + "/json")
            if not status["Running"]:
                break
            time.sleep(0.001)
        if status["Running"] or status["ExitCode"] != 0:
            raise RuntimeError(status)
        return {"api.exec": end-start, "exec.create": created-start, "exec.start": end-created}

    rows = {}
    with open(output, "x", newline="") as stream:
        writer = csv.writer(stream, lineterminator="\n")
        writer.writerow(["engine", "operation", "sample", "ns"])

        def record(i, timings):
            if i < 0:
                return
            for label, ns in timings.items():
                engine = mode + ("-tmpfs" if extract else "") + ("-workspace" if replica else "")
                writer.writerow([engine, label, i, ns])
                rows.setdefault(label, []).append(ns)
            stream.flush()

        def timed(i, label, expected, *args):
            start = now()
            actual = cli(*args)
            elapsed = now() - start
            if actual != expected:
                raise RuntimeError((label, actual[:128], expected[:128]))
            record(i, {label: elapsed})

        print(cli("--version").decode().strip(), mode, flush=True)
        # Preload and verify the image outside all timed sections.
        cli("run", "-d", "--name", holder, "--network", "none", "alpine", "sleep", "600")
        try:
            print("guest", cli("exec", holder, "uname", "-rm").decode().strip(), flush=True)
            if mode == "pair":
                # The holder pins Alpine. Give the same layers another valid
                # manifest digest so the timed cold create still misses.
                store = root / "store"
                digest = (store / "ref-alpine@latest").read_text().removeprefix("sha256:")
                manifest = (store / digest).read_bytes() + b" "
                cold = hashlib.sha256(manifest).hexdigest()
                (store / cold).write_bytes(manifest)
                (store / "ref-wick-cold@latest").write_text("sha256:" + cold)
            for i in range(-WARMUPS, SAMPLES):
                record(i, execute())
                timed(i, "cli.exec", b"", "exec", holder, "true")
                if mode != "serve":
                    record(i, lifecycle(i + WARMUPS))
            if mode != "serve":
                # Probe head-of-line blocking. Confirm the competing request
                # began before create returned, outside of the idle trials.
                with ThreadPoolExecutor(max_workers=1) as pool:
                    # Alternating the other slot's image forces real cache
                    # misses while the original Alpine service stays up.
                    trials = ("", "miss.") if mode == "pair" else ("",)
                    for prefix_name in trials:
                        for i in range(-WARMUPS, SAMPLES):
                            if prefix_name:
                                lifecycle(i + WARMUPS, image="wick-test")
                            sent = threading.Event()
                            image = "wick-cold" if prefix_name else "alpine"
                            pending = pool.submit(lifecycle, i + WARMUPS, sent, image)
                            if not sent.wait(5):
                                raise TimeoutError("create did not start")
                            time.sleep(0.002)
                            begin = now()
                            phases = execute()
                            created = pending.result()
                            # Fast engines can finish create before the probe.
                            # Classify every sample and keep the fixed delay.
                            state = "busy." if created > begin else "after."
                            record(i, {prefix_name+state+k: v for k, v in phases.items()})
        finally:
            cli("kill", holder)
            cli("rm", holder)
        if mode != "pair":
            for i in range(-WARMUPS, SAMPLES):
                timed(i, "cli.run", b"", "run", "--rm", "--network", "none", "alpine", "true")

        # The same 256 warm files and verified checksum on both paths.
        checksums = []
        for i in range(256):
            name = f"f{i:03}"
            data = bytes([i]) * 1024
            (project / name).write_bytes(data)
            checksums.append(f"{hashlib.sha256(data).hexdigest()}  {name}\n")
        expected = (hashlib.sha256("".join(checksums).encode()).hexdigest() + "  -\n").encode()
        cli("run", "-d", "--name", holder, "--network", "none",
            "-v", f"{project}:/src:ro", "alpine", "sleep", "600")
        try:
            cli("exec", holder, "sh", "-ec", "mkdir /tmp/local; cp /src/f* /tmp/local/")
            for i in range(-WARMUPS, SAMPLES):
                for key in (("local", "bind") if i % 2 else ("bind", "local")):
                    folder = "/src" if key == "bind" else "/tmp/local"
                    for op, cmd, check in [
                        ("stat", "stat -c %s f* | wc -l", b"256\n"),
                        ("read", "sha256sum f* | sha256sum", expected),
                    ]:
                        timed(i, key+"."+op, check, "exec", holder, "sh", "-ec",
                              f"cd {folder}; set -o pipefail; {cmd}")
            if replica:
                leaf = project / "f000"
                stamp = leaf.stat()
                for i in range(-WARMUPS, SAMPLES):
                    for kind in ("inplace", "replace"):
                        value = hashlib.sha256(f"{i}/{kind}".encode()).hexdigest() * 16
                        target = leaf if kind == "inplace" else project / "swap"
                        target.write_text(value)
                        os.utime(target, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                        if target != leaf:
                            target.replace(leaf)
                        start = now()
                        execute(["sh", "-ec", f"""test "$(cat /src/f000)" = '{value}'"""])
                        record(i, {"edit." + kind: now() - start})
        finally:
            cli("kill", holder)
            cli("rm", holder)
        if mode == "serve":
            for i in range(-WARMUPS, SAMPLES):
                start = now()
                raw = cli("run", "--rm", "--network", "none", "wick-test", "copyup")
                elapsed = now() - start
                first, second = map(int, raw.split())
                record(i, {"copyup.first": first, "copyup.second": second, "copyup.cli": elapsed})
        # Subtract within each alternating round before computing percentiles.
        for op in ("stat", "read"):
            mounted, local = rows["bind." + op], rows["local." + op]
            if len(mounted) != SAMPLES or len(local) != SAMPLES:
                raise RuntimeError(("incomplete mount comparison", op))
            rows["penalty." + op] = [a - b for a, b in zip(mounted, local)]
        for label, values in rows.items():
            p95 = sorted(values)[math.ceil(len(values)*0.95)-1]
            print(label, len(values), round(statistics.median(values)/1e6, 3),
                  round(p95/1e6, 3), flush=True)


def wick(probe, staging, kernel, program, mode, output):
    replica = mode.endswith("-workspace")
    mode = mode.removesuffix("-workspace")
    extract = mode.endswith("-tmpfs")
    mode = mode.removesuffix("-tmpfs")
    if mode not in ("serve", "pair"):
        raise ValueError(mode)
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name, \
            tempfile.TemporaryDirectory(dir=staging) as stage:
        root = Path(name)
        project = root / "project"
        project.mkdir()
        store = root / "store"
        store.mkdir()
        import image_fixture
        image_fixture.seed(store, program, copyup=True)
        args = [probe, stage, kernel, mode]
        if extract:
            args.append("root=tmpfs")
        grant = "workspace-ro" if replica else "project-ro"
        args.extend([f"{grant}={project}", f"store={store}"])
        with tempfile.TemporaryFile() as log, subprocess.Popen(args, stdout=log, stderr=log) as vm:
            try:
                for _ in range(300):
                    text = os.pread(log.fileno(), 65536, 0).decode(errors="replace")
                    if "DOCKER_HOST=unix://" in text:
                        path = text.split("DOCKER_HOST=unix://")[1].splitlines()[0]
                        break
                    if vm.poll() is not None:
                        raise RuntimeError(text[-1000:])
                    time.sleep(0.05)
                else:
                    raise TimeoutError("no Wick socket")
                measure(path, project, root, output, mode, extract, replica)
                print("manifest", (store / "ref-alpine@latest").read_text())
                # All CLI children are reaped. Only the VM exits in this interval.
                before = resource.getrusage(resource.RUSAGE_CHILDREN)
                vm.terminate()
                if vm.wait(timeout=15):
                    raise RuntimeError("Wick shutdown failed")
                after = resource.getrusage(resource.RUSAGE_CHILDREN)
                cpu = after.ru_utime - before.ru_utime + after.ru_stime - before.ru_stime
                print("VM process CPU ms", round(cpu * 1000, 2))
            finally:
                if vm.poll() is None:
                    vm.kill()
                vm.wait()
                if sys.exc_info()[0] is not None:
                    log.seek(0, 2)
                    print(os.pread(log.fileno(), 1500, max(0, log.tell()-1500)).decode(errors="replace"))
                log.seek(0)
                for line in log:
                    if line.startswith((b"info: prepared base slot=", b"info: tree handoff",
                                        b"info: visibility lookup=", b"info: Wick filesystem",
                                        b"info: guest powered off")):
                        print(line.decode(errors="replace").rstrip())


if __name__ == "__main__":
    _, engine, path, share, output = sys.argv
    if engine not in ("colima", "kiri") or not Path(path).is_socket():
        raise ValueError("expected engine name and explicit Unix socket")
    with tempfile.TemporaryDirectory(dir=share) as work, tempfile.TemporaryDirectory() as root:
        measure(path, Path(work), Path(root), output, engine)
