"""Provision a new, private BuildKit disk. Never refresh or truncate an existing disk."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tarfile
import tempfile

# github.com/moby/buildkit/releases/tag/v0.26.2, Linux ARM64 release asset digest.
RELEASE = "buildkit-v0.26.2.linux-arm64.tar.gz"
URL = "https://github.com/moby/buildkit/releases/download/v0.26.2/" + RELEASE
DIGEST = "9911bf7081398155ca67edbf9620702b815ba9d8b8c58b4f860f5ed01602bb6d"
LIMIT = 128 * 1024 * 1024
TOOLS = ("bin/buildkitd", "bin/buildkit-runc")
EMULATOR = "bin/buildkit-qemu-x86_64"


def unpack(archive, root, tools=TOOLS):
    with archive.open("rb") as src:
        size = os.fstat(src.fileno()).st_size
        if not 0 < size <= LIMIT:
            raise ValueError("invalid BuildKit release size")
        digest = hashlib.sha256()
        for _ in range(128):
            chunk = src.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
        if src.read(1) or digest.hexdigest() != DIGEST:
            raise ValueError("unexpected BuildKit release digest")
        src.seek(0)
        with tarfile.open(fileobj=src, mode="r:gz") as release:
            for name in tools:
                item = release.getmember(name)
                if not item.isfile() or not 0 < item.size <= LIMIT:
                    raise ValueError(name)
                with release.extractfile(item) as binary, (root / name).open("xb") as out:
                    shutil.copyfileobj(binary, out)
                (root / name).chmod(0o755)


def provision(path, archive, mkfs, gib, emulator_only=False):
    if not path.is_absolute() or not 1 <= gib <= 128:
        raise ValueError("expected an absolute disk path and 1–128 GiB")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    state = path.parent.lstat()
    if not stat.S_ISDIR(state.st_mode) or state.st_uid != os.getuid() or state.st_mode & 0o077:
        raise ValueError("the builder state directory must be private (0700)")
    emulator = Path(str(path) + ".qemu-x86_64")
    if not emulator_only and os.path.lexists(path):
        raise FileExistsError(path)
    with tempfile.TemporaryDirectory(dir=path.parent) as work:
        tmp = Path(work)
        if archive is None:
            archive = tmp / RELEASE
            subprocess.run(["curl", "-fLsS", "--proto", "=https", "--max-filesize", str(LIMIT),
                            "--max-time", "300", "-o", archive, URL], check=True)
        root = tmp / "root"
        for name in ("etc/ssl/certs", "sys", "proc", "dev", "var/lib", "run", "tmp", "root", "bin"):
            (root / name).mkdir(parents=True)
        tools = (EMULATOR,) if emulator_only else (*TOOLS, EMULATOR)
        unpack(archive, root, tools)
        if not os.path.lexists(emulator):
            os.link(root / EMULATOR, emulator)
        (root / EMULATOR).unlink()
        if emulator_only:
            return
        shutil.copyfile("/etc/ssl/cert.pem", root / "etc/ssl/certs/ca-certificates.crt")
        (root / "etc/resolv.conf").write_text("nameserver 10.73.0.3\n")
        (root / "etc/hosts").write_text("127.0.0.1 localhost\n")
        disk = tmp / "disk"
        disk.touch(mode=0o600, exist_ok=False)
        subprocess.run([mkfs, "-q", "-t", "ext4", "-b", "4096", "-m", "0", "-d", root,
                        "-F", disk, f"{gib}G"], check=True, timeout=180)
        os.link(disk, path)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("disk", type=Path)
    parser.add_argument("--archive", type=Path, help="use a local copy of " + RELEASE)
    parser.add_argument("--mkfs", default="/opt/homebrew/opt/e2fsprogs/sbin/mke2fs")
    parser.add_argument("--gib", default=16, type=int)
    parser.add_argument("--emulator-only", action="store_true")
    args = parser.parse_args()
    provision(args.disk, args.archive, args.mkfs, args.gib, args.emulator_only)
