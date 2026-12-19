"""Fault injection and idle measurements for disposable Wick pair sessions."""
import hashlib
import os
import re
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
    if mode in ("--workspace-scale", "--workspace-watched", "--workspace-bulk"):
        scale(cli, start, check, work, marker, env["DOCKER_HOST"].removeprefix("unix://"))
        if mode == "--workspace-bulk":
            invalidate(cli, check, work, marker)
    elif mode == "--workspace-idle":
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

        # Cross the watch budget while keeping the 12 MiB payload.
        for i in range(128, 507):
            (nested / str(i)).write_text(str(i))
        check()
        (nested / "0").write_text("x")
        check()
        print("verified 512-entry fallback", flush=True)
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


def scale(cli, start, check, work, marker, socket):
    """96 directories plus 4,608 distinct 1 KiB files fill the manifest."""
    for i in range(96):
        directory = work / f"d{i}"
        directory.mkdir()
        for j in range(48):
            (directory / str(j)).write_bytes(f"{i}/{j}".encode().ljust(1024, b"."))
    cli("pull", "alpine")
    before = time.monotonic_ns()
    start("exec sleep 120")
    cli("exec", "dev", "test", "-f", "d95/47")
    print("cold through first exec ms", (time.monotonic_ns() - before) / 1e6, flush=True)
    check()
    for edit in (False, True):
        times = []
        for turn in range(10):
            expected = "95/47"
            if edit:
                expected = f"t{turn:04d}"
                leaf = work / "d95/47"
                temp = work / "d95/tmp" if turn % 2 else leaf
                prior = leaf.stat()
                temp.write_bytes(expected.encode().ljust(1024, b"."))
                os.utime(temp, ns=(prior.st_atime_ns, prior.st_mtime_ns))
                if temp != leaf:
                    temp.replace(leaf)
            before = time.monotonic_ns()
            result = cli("exec", "dev", "head", "-c", "5", "d95/47")
            times.append(round((time.monotonic_ns() - before) / 1e6, 2))
            if result.stdout != expected.encode():
                raise RuntimeError(result)
        print("edit" if edit else "clean", "exec ms", times, flush=True)
    engine_edits(socket, work)
    prior = marker.read_bytes()
    overflow = work / "overflow"
    overflow.touch()
    cli("exec", "dev", "touch", "/tmp/ran", fails=True)
    if marker.read_bytes() != prior:
        raise RuntimeError("overflow replaced the last valid manifest")
    overflow.unlink()
    check()
    print("verified 4608 files, overflow rejection and retry", flush=True)


def verify_scale(transcript, mode):
    watches = 4704 if mode == "--workspace-watched" else 0
    if f"entries=4704 watches={watches} " not in transcript:
        raise RuntimeError("unexpected workspace watch count, check the descriptor limit")
    if mode == "--workspace-bulk":
        stats = re.search(r"bulk_passes=(\d+) bulk_reads=(\d+) bulk_fallbacks=(\d+)", transcript)
        if not stats or int(stats[1]) < 40 or int(stats[2]) != 30 or int(stats[3]) != 4:
            raise RuntimeError(("unexpected bulk discovery", stats))
    reads = re.findall(r"workspace source_bytes=(\d+)", transcript)
    # Renaming a directory requires transferring its 48 files under new paths.
    renamed = 48 if mode == "--workspace-bulk" else 0
    if reads != [str((4608 + 10 + 20 + renamed) * 1024)]:
        raise RuntimeError(("unexpected project read volume", reads, renamed))


def engine_edits(socket, work):
    from architecture_bench import request
    samples = []
    for turn in range(20):
        expected = f"x{turn:04d}"
        (work / "d95/47").write_bytes(expected.encode().ljust(1024, b"."))
        command = ["sh", "-ec", f'test "$(head -c 5 d95/47)" = {expected}']
        before = time.monotonic_ns()
        created = request(socket, "POST", "/containers/dev/exec",
                          dict(Cmd=command, AttachStdout=True, AttachStderr=True))
        route = "/exec/" + created["Id"]
        request(socket, "POST", route + "/start", dict(Detach=False, Tty=False), True)
        status = request(socket, "GET", route + "/json")
        samples.append(round((time.monotonic_ns() - before) / 1e6, 2))
        if status["Running"] or status["ExitCode"] != 0:
            raise RuntimeError(status)
    print("Engine verified edit ms", samples, flush=True)


def invalidate(cli, check, work, marker):
    # Operate at the exact entry limit. Neither attack adds a project name.
    (work / "d1").rename(work / "moved")
    check()
    leaf = work / "moved/1"
    outside = work.parent / "outside"
    for symbolic in (False, True):
        check()
        prior = marker.read_bytes()
        if symbolic:
            leaf.rename(outside)
            leaf.symlink_to(outside)
        else:
            os.link(leaf, outside)
        cli("exec", "dev", "touch", "/tmp/ran", fails=True)
        if marker.read_bytes() != prior:
            raise RuntimeError("rejected link changed publication")
        if symbolic:
            leaf.unlink()
            outside.rename(leaf)
        else:
            outside.unlink()
        check()
    print("verified subtree rename, hard link and symlink denial, and retry", flush=True)
