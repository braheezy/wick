"""Verify the Git-enabled builder disk and optionally boot a local worker."""
import argparse
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tarfile
import tempfile
import threading
import time


def libraries(data):
    # ELF gABI, ELF64 section headers and .dynamic DT_NEEDED, EM_AARCH64.
    if data.startswith(b"#!"):
        assert data.startswith(b"#!/bin/sh")
        return set()
    assert data[:6] == b"\x7fELF\x02\x01" and struct.unpack_from("<H", data, 18)[0] == 183
    offset, = struct.unpack_from("<Q", data, 40)
    size, count = struct.unpack_from("<HH", data, 58)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, offset + i * size) for i in range(count)]
    result = set()
    for section in sections:
        if section[1] != 6:
            continue
        strings = sections[section[6]][4]
        for pos in range(section[4], section[4] + section[5], 16):
            tag, value = struct.unpack_from("<QQ", data, pos)
            if tag == 1:
                result.add(data[strings + value:].split(b"\0", 1)[0].decode())
    return result


def check_files(root, packages, debugfs, disk):
    lock = Path(__file__).resolve().parents[1] / "builder/git-tools.lock"
    needed = set()
    for block in lock.read_text().split("@ ")[1:]:
        header, *members = block.splitlines()
        name, checksum, _ = header.split()
        path = packages / name
        assert hashlib.sha256(path.read_bytes()).hexdigest() == checksum
        with tarfile.open(path, "r:gz", ignore_zeros=True) as archive:
            for member in members:
                source, *targets = member.split()
                data = archive.extractfile(source).read()
                if source.endswith(("git-sh-setup", "git-sh-i18n")):
                    assert data.startswith(b"#")
                else:
                    needed.update(libraries(data))
                for target in targets:
                    dest = root / target
                    dest.parent.mkdir(exist_ok=True, parents=True)
                    result = subprocess.run([debugfs, "-R", "stat /" + target, disk],
                                            check=True, capture_output=True)
                    assert b"0755" in result.stdout, target
                    subprocess.run([debugfs, "-R", f"dump /{target} {dest}", disk],
                                   check=True, capture_output=True)
                    assert dest.read_bytes() == data, target
    # musl resolves its libc SONAME to the interpreter itself.
    assert (root / "lib/ld-musl-aarch64.so.1").is_file()
    for lib in needed - {"libc.musl-aarch64.so.1"}:
        assert (root / "usr/lib" / lib).is_file(), lib


def verify(args, root):
    disk = root / "test.ext4"
    cmd = [args.client, "engine", "provision", disk, "--archive", args.archive, "--gib", "1", "--git-packages"]
    bad = root / "bad"
    bad.mkdir()
    first = (Path(__file__).resolve().parents[1] / "builder/git-tools.lock").read_text().split()[1]
    (bad / first).write_bytes(b"not an APK")
    result = subprocess.run(cmd + [bad], capture_output=True, timeout=60)
    assert result.returncode and b"InvalidGitPackageDigest" in result.stderr, result.stderr
    assert list(root.iterdir()) == [bad]
    subprocess.run(cmd + [args.packages], check=True, timeout=60)
    subprocess.run([args.tools / "e2fsck", "-fn", disk], check=True)
    output = root / "tree"
    output.mkdir()
    check_files(output, args.packages, args.tools / "debugfs", disk)


def start_fixture(client, env, root):
    # Reuse the validated tools from the test disk as scratch image inputs.
    context = root / "server"
    context.mkdir()
    for path in ("usr/bin/git", "usr/lib/libz.so.1", "usr/lib/libpcre2-8.so.0", "lib/ld-musl-aarch64.so.1"):
        dest = context / path
        dest.parent.mkdir(exist_ok=True, parents=True)
        shutil.copyfile(root / "tree" / path, dest)
        dest.chmod(0o755)
    source = Path(__file__).resolve().parent / "git_fixture"
    shutil.copyfile(root / "client.pub", context / "client.pub")
    subprocess.run(["go", "build", "-mod=readonly", "-o", context / "server", "."], cwd=source, check=True, timeout=120,
                   env=dict(os.environ, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0"))
    (context / "Dockerfile").write_text('FROM scratch\nCOPY . /\nRUN ["/server"]\n')
    proc = subprocess.Popen([client, "buildx", "build", "--progress=plain", "--no-cache", "server"],
                            env=env, cwd=root, stderr=subprocess.PIPE, text=True)
    timer = threading.Timer(60, proc.kill)
    timer.start()
    try:
        for line in proc.stderr:
            if "test git ready" in line:
                return proc
            print(line.rstrip())
        raise RuntimeError("fixture did not start")
    finally:
        timer.cancel()


def test_context(client, env, root, engine, url, *extra, denied=False):
    from compose_menu_test import reply_snapshot
    (root / "compose.yaml").write_text(f"name: testgit\nservices:\n  app:\n    build: {url}\n")
    with subprocess.Popen([client, "compose", "build", "--check", *extra], cwd=root, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
        try:
            reply_snapshot(engine)
            out, _ = proc.communicate(timeout=30)
            if denied:
                assert proc.returncode != 0 and "ssh" in out.lower() and "origin/main" not in out, out
                return
            assert proc.returncode == 0 and "no warnings found" in out, out
            assert "refs/heads/main" in out and "origin/main" in out, out
            print(out.strip())
        finally:
            if proc.poll() is None:
                proc.kill()


def capture_load(engine):
    from compose_menu_test import reply
    with engine.accept()[0] as conn:
        conn.settimeout(5)
        with conn.makefile("rb") as src:
            assert src.readline().startswith(b"POST /v1.52/images/load?quiet=1 ")
            headers = http.client.parse_headers(src)
            assert headers["Transfer-Encoding"] == "chunked"
            data = bytearray()
            while True:
                size = int(src.readline(32), 16)
                assert size + len(data) <= 1 << 20
                data.extend(src.read(size))
                assert src.read(2) == b"\r\n"
                if size == 0:
                    break
        reply(conn, "200 OK", b"{}\n")
    with tarfile.open(fileobj=io.BytesIO(data)) as image:
        row, = json.load(image.extractfile("manifest.json"))
        assert any(tag.endswith("testgit-app:latest") for tag in row["RepoTags"]), row
        layer, = row["Layers"]
        with tarfile.open(fileobj=io.BytesIO(image.extractfile(layer).read())) as files:
            assert files.extractfile("marker").read() == b"/release.git"


def build_ssh(client, env, root, engine):
    from compose_menu_test import reply_snapshot
    (root / "compose.yaml").write_text("""name: testgit
services:
  app:
    build:
      context: git@127.0.0.1:/release.git#main
      ssh: [default=./agent]
""")
    with subprocess.Popen([client, "compose", "build"], cwd=root, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
        try:
            reply_snapshot(engine)
            capture_load(engine)
            out, _ = proc.communicate(timeout=15)
            assert proc.returncode == 0 and "origin/main" in out, out
            print(out.strip())
        except Exception:
            if proc.poll() is None:
                proc.kill()
            print(proc.communicate()[0])
            raise


def check_ssh(client, env, root, engine):
    # The developer's agent and keys are never inherited by the test client.
    env = dict(env, SSH_AUTH_SOCK=str(root / "agent"))
    with subprocess.Popen(["ssh-agent", "-D", "-a", env["SSH_AUTH_SOCK"]], env=env,
                          stdout=subprocess.DEVNULL) as agent:
        try:
            for _ in range(100):
                if (root / "agent").exists() or agent.poll() is not None:
                    break
                time.sleep(.02)
            subprocess.run(["ssh-add", "-q", root / "client"], env=env, check=True, timeout=5)
            build_ssh(client, env, root, engine)
            url = "ssh://git@127.0.0.1/private.git#main"
            test_context(client, env, root, engine, url, denied=True)
            test_context(client, env, root, engine, url, "--ssh=default")
        finally:
            agent.terminate()


def live(args, root):
    client = Path(args.client).resolve()
    endpoint = root / "worker"
    env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{root}/engine",
               BUILDKIT_HOST=f"unix://{endpoint}")
    with socket.socket(socket.AF_UNIX) as engine, (root / "log").open("wb") as log:
        engine.bind(str(root / "engine"))
        engine.listen()
        engine.settimeout(5)
        vm = subprocess.Popen([args.launcher, args.kernel, root / "test.ext4", endpoint, "10"],
                              env=env, stderr=log, stdout=log)
        try:
            for _ in range(100):
                if endpoint.exists() or vm.poll() is not None:
                    break
                time.sleep(.05)
            assert endpoint.exists() and vm.poll() is None
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", root / "client"],
                           env=env, check=True, timeout=5)
            server = start_fixture(client, env, root)
            try:
                check_ssh(client, env, root, engine)
                test_context(client, env, root, engine, "git://127.0.0.1:19418/src#main")
                test_context(client, env, root, engine, "http://127.0.0.1:19419/src.git#main")
            finally:
                server.kill()
                server.wait(timeout=5)
        finally:
            vm.terminate()
            try:
                vm.wait(timeout=35)
            except subprocess.TimeoutExpired:
                vm.kill()
                vm.wait()
                raise
            finally:
                print((root / "log").read_text(errors="replace")[-1600:])
        assert vm.returncode == 0 and not endpoint.exists()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("client")
    parser.add_argument("archive")
    parser.add_argument("packages", type=Path)
    parser.add_argument("--tools", type=Path, default=Path("/opt/homebrew/opt/e2fsprogs/sbin"))
    parser.add_argument("--kernel", help="also test Git and HTTP on a disposable builder VM")
    parser.add_argument("--launcher", default="zig-out/libexec/wick-builder")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        args = parser.parse_args()
        verify(args, Path(directory))
        if args.kernel:
            live(args, Path(directory))
    print("Verified builder Git package digests, ARM64 executable dependencies and ext4 contents")
