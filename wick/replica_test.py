"""Fault injection and idle measurements for disposable Wick pair sessions."""
import hashlib
import subprocess
import time


def run(docker, env, work, stage, pid, mode):
    def cli(*args, fails=False):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=30)
        if bool(result.returncode) != fails:
            raise RuntimeError(result)
        return result

    def start(command):
        cli("run", "-d", "--name", "dev", "-v", f"{work}:/work:ro",
            "-w", "/work", "alpine", "sh", "-ec", command)

    def check():
        # Verify all file names and bytes, including the absence of stale files.
        expected = sorted(hashlib.sha256(p.read_bytes()).hexdigest() + "  ./" +
                          p.relative_to(work).as_posix() for p in work.rglob("*") if p.is_file())
        result = cli("exec", "dev", "sh", "-ec",
                     "test ! -e /tmp/ran; find . -type f -exec sha256sum {} + | LC_ALL=C sort | sha256sum")
        digest = hashlib.sha256("".join(line + "\n" for line in expected).encode()).hexdigest()
        if result.stdout.split()[:1] != [digest.encode()]:
            raise RuntimeError(("replica mismatch", result))

    marker = stage / "wick-workspace"
    if mode == "--workspace-idle":
        cli("run", "-d", "--name", "peer", "alpine", "sleep", "120")
        cli("exec", "peer", "true")
        measure(pid, "peer only")
        for i in range(256):
            (work / str(i)).write_bytes(b"before")
        start("exec sleep 120")
        check()
        measure(pid, "clean")
        prior = marker.read_bytes()
        (work / "0").write_bytes(b"after")
        measure(pid, "dirty")
        if marker.read_bytes() != prior:
            raise RuntimeError("unexpected background publication")
        check()
        cli("stop", "-t", "0", "peer")
        cli("rm", "peer")
    else:
        nested = work / "nested"
        nested.mkdir()
        for i in range(128):
            (nested / str(i)).write_text(str(i))
        (work / "z").write_bytes(b"original")
        start("while test -e nested; do sleep 0.01; done; echo partial; exec sleep 120")
        check()
        original = marker.read_bytes()

        def publish(data):
            temp = stage / "inject"
            temp.write_bytes(data)
            temp.replace(marker)

        # WR01 deletes nested first, then discovers a source digest mismatch.
        body = b"WR01\x01\x01z" + hashlib.sha256(b"wrong").digest()
        try:
            for data, reason in ((bytes(32) + body, b"BadManifest"),
                                 (hashlib.sha256(body).digest() + body, b"WorkspaceChanged")):
                publish(data)
                result = cli("exec", "dev", "touch", "/tmp/ran", fails=True)
                if result.returncode != 126 or reason not in result.stderr:
                    raise RuntimeError(result)
            for _ in range(30):
                if b"partial" in cli("logs", "dev").stdout:
                    break
                time.sleep(0.05)
            else:
                raise RuntimeError("running reader never saw a partial apply")
        finally:
            publish(original)
        check()
        cli("stop", "-t", "0", "dev")
        cli("rm", "dev")
        print("verified failed exec and same-generation rebuild after partial apply", flush=True)

        # Exit PID 1 during transfer. Namespace teardown kills the applying helper.
        sentinel = work / "sentinel"
        sentinel.touch()
        start("while test -e sentinel; do sleep 0.005; done; exit 23")
        check()
        for i in range(3):
            (work / f"block{i}").write_bytes(bytes([i]) * (4 * 1024 * 1024))
        sentinel.unlink()
        result = cli("exec", "dev", "echo", "unexpected", fails=True)
        if result.stdout or cli("wait", "dev").stdout.strip() != b"23":
            raise RuntimeError(result)
        cli("rm", "dev")
        start("exec sleep 120")
        check()
        print("verified service exit during refresh and clean restart", flush=True)

        # 508 nested files, one directory, z and three blocks would exceed 512.
        for i in range(128, 507):
            (nested / str(i)).write_text(str(i))
        check()
        (nested / "0").write_text("x")
        check()
        overflow = nested / "507"
        overflow.touch()
        cli("exec", "dev", "touch", "/tmp/ran", fails=True)
        overflow.unlink()
        check()
        print("verified 512-entry fallback, overflow rejection and retry", flush=True)
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")


def measure(pid, label):
    def cpu():
        value = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "time="], text=True)
        minutes, seconds = value.strip().split(":")
        return 60 * int(minutes) + float(seconds)

    time.sleep(1)
    before = cpu()
    start = time.monotonic()
    time.sleep(10)
    used = cpu() - before
    elapsed = time.monotonic() - start
    print(label, "CPU seconds", round(used, 2), "wall seconds", round(elapsed, 2),
          "percent of one core", round(100 * used / elapsed, 2), flush=True)
