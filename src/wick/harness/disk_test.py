"""Run the disk replica through independent Wick VMs on one disposable image."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile
import time

import workspace_bench


def run(probe, staging, image, seed, large, watcher=None, transport=None):
    docker = shutil.which("docker")
    if not docker:
        raise RuntimeError("Docker CLI required")
    groups, width = (1000, 100) if large else (96, 48)
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name:
        root = Path(name)
        work, store, disk = root / "project", root / "store", root / "disk.ext4"
        work.mkdir()
        store.mkdir(mode=0o700)
        shutil.copyfile(seed, disk)
        print("preparing files", groups * width, flush=True)
        manifest, files = workspace_bench.fixture(work, groups, width)
        env = dict(PATH=os.environ["PATH"], HOME=name, DOCKER_CONFIG=str(root / "config"))
        mode = "workspace-follow-trace" if watcher else "workspace-disk"
        if watcher:
            import image_fixture
            image_fixture.seed(store, watcher)
            if transport:
                mode = f"workspace-transport={transport}"
            else:
                (work / "d0000/f000").rename(work / "save")
        for boot in range(1 if watcher else (3 if large else 4)):
            with tempfile.TemporaryDirectory(dir=staging) as stage:
                args = [probe, stage, image, "pair", f"volumes={disk}", mode,
                        f"workspace-ro={work}", f"store={store}"]
                with ThreadPoolExecutor(1) as pool, subprocess.Popen(
                    args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
                ) as vm:
                    line = ""
                    for line in vm.stdout:
                        if "DOCKER_HOST=" in line:
                            env["DOCKER_HOST"] = line.split("DOCKER_HOST=")[1].strip()
                            break
                    else:
                        raise RuntimeError(("no socket", line))
                    output = pool.submit(vm.stdout.read, 8 * 1024 * 1024)
                    try:
                        if transport:
                            import transport_test
                            samples = transport_test.exercise(docker, env, work, files, transport)
                        elif watcher:
                            import continuous_test
                            saves = continuous_test.exercise(vm, docker, env, work, large)
                        else:
                            exercise(docker, env, work, Path(stage), manifest, files, boot, large)
                        if boot == 1:
                            vm.kill()
                        else:
                            vm.terminate()
                        vm.wait(timeout=30)
                        log = output.result(timeout=10)
                        if boot != 1:
                            if vm.returncode or "VM resources released" not in log or "flushes=" not in log:
                                raise RuntimeError(log[-1500:])
                            if transport:
                                transport_test.report(samples, log, transport)
                                return
                            if watcher:
                                continuous_test.report(saves, log)
                                print(re.search(r"workspace scans=.*", log)[0],
                                      re.search(r"workspace direct=.*", log)[0], flush=True)
                                if "workspace refresh failed" in log:
                                    raise RuntimeError(log[-1500:])
                                return
                            count = int(re.search(r"workspace source_bytes=(\d+)", log)[1])
                            print("boot", boot, "source bytes", count, flush=True)
                            if boot == 0:
                                if log.count("replacements=1 header=151 ") != 4:
                                    raise RuntimeError("missing incremental publication")
                                print(re.search(r"disk workspace entries=.*", log)[0], flush=True)
                            if boot == 0 and count != (len(files) + 4) * 1024:
                                raise RuntimeError("unexpected source reads")
                            if boot == 2 and count != 1024:
                                raise RuntimeError("expected recovery of exactly one missing file")
                    except Exception:
                        vm.kill()
                        print(output.result(timeout=10)[-2800:])
                        raise


def exercise(docker, env, work, stage, manifest, files, boot, large):
    def cli(*args, fails=False):
        result = subprocess.run([docker, *args], env=env, capture_output=True,
                                timeout=180 if large else 60)
        if bool(result.returncode) != fails:
            raise RuntimeError(result)
        return result

    def check():
        h = sha256()
        for line in sorted(manifest[pos:pos+32].hex() + "  ./" + name + "\n" for name, pos in files):
            h.update(line.encode())
        result = cli("exec", "dev", "sh", "-ec",
                     "test ! -e /tmp/ran; find . -type f -exec sha256sum {} + | LC_ALL=C sort | sha256sum")
        if result.stdout.split()[:1] != [h.hexdigest().encode()]:
            raise RuntimeError(("wrong guest tree", result))

    if boot == 0:
        cli("pull", "alpine")
        cli("volume", "create", "persist")
    if boot == 2:
        cli("volume", "rm", "fence")
    if cli("volume", "ls", "-q").stdout.splitlines() != [b"persist"]:
        raise RuntimeError("replica leaked into volume inventory")
    first = files[0][0]
    command = f"while test -e {first}; do sleep 0.02; done; echo partial; exec sleep 300"
    started = time.monotonic()
    cli("run", "-d", "--name", "dev", "-v", f"{work}:/work:ro", "-w", "/work",
        "alpine", "sh", "-ec", command if boot == 1 else "exec sleep 300")
    stats = cli("exec", "dev", "stat", "-f", "-c", "%t", ".")
    if stats.stdout.strip() != b"ef53":
        raise RuntimeError(stats)
    print("boot", boot, "ready seconds", round(time.monotonic() - started, 3), flush=True)
    cli("exec", "dev", "touch", "forbidden", fails=True)
    marker = stage / "wick-workspace"
    if boot == 0:
        for turn in range(4):
            name, offset = files[-turn-1]
            leaf = work / name
            temp = leaf.with_name("save") if turn % 2 else leaf
            stamp = leaf.stat()
            data = f"edit-{turn}".encode().ljust(1024, b".")
            temp.write_bytes(data)
            os.utime(temp, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            if temp != leaf:
                temp.replace(leaf)
            manifest[offset:offset+32] = sha256(data).digest()
            before = time.monotonic()
            if cli("exec", "dev", "cat", name).stdout != data:
                raise RuntimeError("missed edit")
            print("edit ms", round(1000 * (time.monotonic() - before), 2), flush=True)
            with marker.open("rb") as stream:
                head = stream.read(151)
            if (head[:4] != b"WD01" or head[72:104] != sha256(manifest).digest() or
                    head[105:115] != name.encode() or int.from_bytes(head[147:], "little") != offset):
                raise RuntimeError("expected one changed record")
        for i, (name, offset) in enumerate(files[1:17]):
            data = bytes([i]) * 1024
            (work / name).write_bytes(data)
            manifest[offset:offset+32] = sha256(data).digest()
        if cli("exec", "dev", "cat", name).stdout != data:
            raise RuntimeError("missed batch")
        with marker.open("rb") as stream:
            head = stream.read(110)
        if (head[:4] != b"WD02" or head[72:104] != sha256(manifest).digest() or
                head[104:106] != bytes([1, 0]) or int.from_bytes(head[106:], "little") != 16 * 1028):
            raise RuntimeError("expected inline batch")
        if not large:
            verify_bundle_recovery(cli, marker, manifest)
    check()
    if boot == 1:
        # A valid WD01 full publication deletes the first file then encounters
        # an impossible source hash. Kill the VM with the generation invalid.
        _, offset = files[0]
        body = bytearray(manifest)
        body[-32:] = sha256(b"incorrect").digest()
        del body[offset - len(first) - 2:offset + 32]
        payload = bytes(32) + sha256(body).digest()
        temp = stage / "inject"
        temp.write_bytes(b"WD01" + len(payload).to_bytes(4, "little") +
                         sha256(payload).digest() + payload + body)
        temp.replace(marker)
        result = cli("exec", "dev", "touch", "/tmp/ran", fails=True)
        if result.returncode != 126 or b"WorkspaceChanged" not in result.stderr:
            raise RuntimeError(result)
        for _ in range(50):
            if b"partial" in cli("logs", "dev").stdout:
                # Force an ext4 journal commit via volume creation on the same disk.
                cli("volume", "create", "fence")
                print("verified partial apply before VM loss", flush=True)
                return
            time.sleep(0.02)
        raise RuntimeError("reader never observed partial tree")
    if boot == 3:
        development(cli, env, work, files)
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
    print("verified full tree", boot, flush=True)


def verify_bundle_recovery(cli, marker, manifest):
    staged = marker.read_bytes()
    end = 40 + int.from_bytes(staged[4:8], "little")
    if staged[end + 16 * 1028:] != manifest:
        raise RuntimeError("missing recovery body")
    temp = marker.with_name("inject")
    # An already acknowledged generation must work without any payload.
    temp.write_bytes(staged[:end])
    temp.replace(marker)
    cli("exec", "dev", "true")
    # A new target with corrupt bytes must never release the command.
    corrupt = bytearray(staged)
    corrupt[40:72] = staged[72:104]
    corrupt[72:104] = sha256(b"next").digest()
    corrupt[8:40] = sha256(corrupt[40:end]).digest()
    corrupt[end + 4] ^= 1
    temp.write_bytes(corrupt)
    temp.replace(marker)
    result = cli("exec", "dev", "touch", "/tmp/ran", fails=True)
    if result.returncode != 126 or b"WorkspaceChanged" not in result.stderr:
        raise RuntimeError(result)
    temp.write_bytes(staged)
    temp.replace(marker)
    # The caller checks the entire tree after recovery without a ready marker.


def development(cli, env, work, files):
    """Keep Git metadata, npm cache and the package source outside the export."""
    root = work.parent
    git = ["git", f"--git-dir={root / 'repo'}", f"--work-tree={work}"]

    def host(*args):
        subprocess.run(args, cwd=work, env=env, check=True, stdout=subprocess.DEVNULL, timeout=60)

    def verify(label, started, paths):
        h = sha256()
        for line in sorted(sha256(p.read_bytes()).hexdigest() + "  ./" +
                           p.relative_to(work).as_posix() + "\n" for p in paths):
            h.update(line.encode())
        barrier = time.monotonic()
        result = cli("exec", "dev", "sh", "-ec",
                     "find . -type f -exec sha256sum {} + | LC_ALL=C sort | sha256sum")
        if result.stdout.split()[:1] != [h.hexdigest().encode()]:
            raise RuntimeError((label, result))
        end = time.monotonic()
        print(label, "through verified tree ms", round(1000 * (end - started), 2),
              "Docker exec ms", round(1000 * (end - barrier), 2), flush=True)

    host(*git, "init", "-q")
    host(*git, "add", ".")
    for path, _ in files[:128]:
        (work / path).write_bytes(b"modified")
    cli("exec", "dev", "sh", "-ec", 'test "$(cat d0000/f000)" = modified')
    start = time.monotonic()
    host(*git, "checkout", "--", ".")
    verify("git checkout", start, [work / path for path, _ in files])
    package = root / "offline"
    package.mkdir()
    (package / "package.json").write_text('{"name":"fixture","version":"1.0.0"}')
    for i in range(128):
        (package / f"{i}.js").write_text(f"module.exports = {i}\n")
    (work / "package.json").write_text('{"private":true,"dependencies":{"fixture":"file:../offline"}}')
    start = time.monotonic()
    host("npm", "install", "--offline", "--install-links", "--ignore-scripts",
         "--no-audit", "--no-fund", "--no-bin-links", "--no-package-lock")
    if not (work / "node_modules/fixture/127.js").is_file():
        raise RuntimeError("missing offline package")
    verify("npm install", start, [p for p in work.rglob("*") if p.is_file()])
