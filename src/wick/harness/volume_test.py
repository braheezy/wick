"""Run the stock CLI across independent Wick processes on one disposable disk."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import fcntl
import os
import shutil
import subprocess
import tempfile
import time
import statistics


def run(probe, staging, program, image, seed, live, service, mode):
    docker = shutil.which("docker")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name:
        print(subprocess.check_output([docker, "--version"], text=True, timeout=5).strip())
        root = Path(name)
        store = root / "store"
        store.mkdir()
        disk = root / "volumes.ext4"
        shutil.copyfile(seed, disk)
        if not live:
            import image_fixture
            image_fixture.seed(store, program)
        # The optional web service reads the volume in a new VM after the writer exits.
        boots = (0, "service", 1, 2, 3) if service else range(4)
        for boot in boots:
            with tempfile.TemporaryDirectory(dir=staging) as stage:
                args = [probe, stage, image, f"volumes={disk}", f"store={store}"]
                serving = boot == "service" and mode in ("--serve-service", "--pair-service")
                if serving:
                    args.insert(3, "pair" if mode == "--pair-service" else "serve")
                if boot == 0:
                    invalid = root / "invalid.ext4"
                    with invalid.open("wb") as stream:
                        stream.truncate(16 * 1024 * 1024)
                    bad = [*args[:3], f"volumes={invalid}", args[-1]]
                    rejected = subprocess.run(bad, capture_output=True, timeout=8)
                    if not rejected.returncode or b"InvalidVolumeDisk" not in rejected.stderr:
                        raise RuntimeError("invalid disk accepted")
                with ThreadPoolExecutor(1) as pool, subprocess.Popen(
                    args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
                ) as vm:
                    output = None
                    try:
                        for line in vm.stdout:
                            if "DOCKER_HOST=" in line:
                                break
                        else:
                            raise RuntimeError("no Docker socket")
                        host = line.split("DOCKER_HOST=")[1].strip()
                        output = pool.submit(vm.stdout.read, 1024 * 1024)
                        env = dict(PATH=os.environ["PATH"], HOME=name, DOCKER_HOST=host,
                                   DOCKER_CONFIG=str(root / "config"))
                        with disk.open("r+b") as locked:
                            try:
                                fcntl.flock(locked, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            except BlockingIOError:
                                pass
                            else:
                                raise RuntimeError("unlocked live disk")
                        if boot == "service":
                            port = service(docker, env, mode)
                            if serving:
                                vm.terminate()
                        else:
                            exercise(docker, env, boot, live)
                        vm.wait(timeout=15)
                        if serving and mode == "--pair-service":
                            import socket
                            with socket.socket() as check:
                                check.settimeout(1)
                                if check.connect_ex(("127.0.0.1", port)) == 0:
                                    raise RuntimeError("listener survived shutdown")
                            with disk.open("r+b") as released:
                                fcntl.flock(released, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        tail = output.result(timeout=5)
                        if vm.returncode or "VM resources released" not in tail or "flushes=" not in tail:
                            raise RuntimeError(tail[-1800:])
                        print(f"volume phase {boot} passed")
                        if boot == 0 and live:
                            print("image", (store / "ref-alpine@latest").read_text())
                    except Exception:
                        vm.kill()
                        if output is not None:
                            print(output.result(timeout=5)[-2000:])
                        raise


def exercise(docker, env, boot, live):
    def cli(*args, ok=True):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=30)
        if (result.returncode == 0) != ok:
            raise RuntimeError(result)
        return result.stdout

    image = "alpine" if live else "wick-test"
    expected = [[], [b"persist"], [b"other", b"persist"]][min(boot, 2)]
    if sorted(cli("volume", "ls", "-q").splitlines()) != expected:
        raise RuntimeError("incorrect volume inventory")
    if boot == 3:
        link = "/bin/sh" if live else "/bin/check"
        for destination in (link + "/child", "/bin"):
            service = ("true",) if live else ("default",)
            cli("run", "-d", "--name", "unsafe", "-v", f"other:{destination}", image, *service)
            if cli("wait", "unsafe") != b"126\n":
                raise RuntimeError("unsafe mount succeeded")
            cli("rm", "unsafe")
        return
    if boot == 0:
        for _ in range(2):
            if cli("volume", "create", "persist") != b"persist\n":
                raise RuntimeError("volume creation failed")
        cli("volume", "create", "--driver", "other", "invalid", ok=False)
        cli("run", "--rm", "-v", "../escape:/data", image, ok=False)
        # The service fixture writes a marker in /work. This one requires no root writes.
        command = ("sleep", "60") if live else ("guard-policy",)
        cli("run", "-d", "--name", "writer", "--read-only", "-v", "persist:/data", image, *command)
        write = ("sh", "-c", "echo from-wick >/data/value") if live else ("check", "volume-write")
        if cli("inspect", "-f", "{{(index .Mounts 0).Name}}", "writer") != b"persist\n":
            raise RuntimeError("volume missing from container inspection")
        cli("volume", "rm", "persist", ok=False)
        if not live and cli("exec", "writer", "check", "check-root") != b"read-only\n":
            raise RuntimeError("writer root should be read-only")
        cli("exec", "writer", *write)
        if live:
            cli("exec", "writer", "ln", "-s", "/image/cache/wick-volumes/other", "/data/link")
            baseline(cli)
        cli("stop", "-t", "0", "writer")
        cli("volume", "rm", "persist", ok=False)
        cli("rm", "writer")
    if boot == 2:
        cli("volume", "rm", "persist")
        cli("volume", "inspect", "persist", ok=False)
        if cli("volume", "ls", "-q") != b"other\n":
            raise RuntimeError("incorrect volume removal")
    if boot != 2 and cli("volume", "inspect", "-f", "{{.Driver}}", "persist") != b"local\n":
        raise RuntimeError("missing local volume")
    script = 'if touch /data/denied 2>&1 | grep -q "Read-only"; then cat /data/value; else exit 12; fi'
    read = ("sh", "-c", script) if live else ("volume-read",)
    source = "other" if boot == 2 else "persist"
    binding = f"type=volume,source={source},target=/data,readonly"
    data = cli("run", "--rm", "--mount", binding, image, *read)
    if data != (b"guard\n" if boot == 2 else b"from-wick\n"):
        raise RuntimeError(data)
    if boot == 1:
        script = "test ! -e /data/value && echo guard >/data/value"
        write = ("sh", "-c", script) if live else ("volume-guard",)
        cli("run", "--rm", "-v", "other:/data", image, *write)
    if boot == 2:
        empty = ("test", "!", "-e", "/data/value") if live else ("volume-empty",)
        cli("run", "--rm", "-v", "persist:/data", image, *empty)


def baseline(cli):
    # Adapted kiri-bench latency sample. Include Docker CLI startup.
    # Record all samples and keep the short I/O workload separate.
    def measure(label, count, *command):
        samples = []
        for n in range(count + 3):
            started = time.monotonic_ns()
            cli("exec", "writer", *command)
            elapsed = time.monotonic_ns() - started
            if n >= 3:
                samples.append(elapsed)
        print(label, "median_ms", statistics.median(samples) / 1e6,
              "p95_ms", sorted(samples)[(95 * count - 1) // 100] / 1e6, "ns", samples)

    measure("cli.exec", 30, "true")
    size = cli("exec", "writer", "sh", "-c", "test -s /bin/busybox && wc -c </bin/busybox")
    print("fsync bytes", int(size))
    measure("cli.exec.volume.fsync", 5, "dd", "if=/bin/busybox", "of=/data/bench",
            "bs=1M", "conv=fsync")
    cli("exec", "writer", "cmp", "/bin/busybox", "/data/bench")
