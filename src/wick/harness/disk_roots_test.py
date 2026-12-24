"""Exercise disk-backed roots with an image larger than the disposable VM.

Requires Apple Silicon, HVF, Docker CLI, registry access and 6 GiB free space.
Use --wide with 16 GiB free to cross 4 GiB on both sides of the gzip decoder.
"""
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

MIB = 1024 * 1024


def seed(store, size, wide):
    """Append one large, compressible USTAR layer without allocating its payload."""
    def read(digest):
        return json.loads((store / digest.split(":")[1]).read_bytes())

    def publish(value, media):
        data = json.dumps(value).encode()
        key = hashlib.sha256(data).hexdigest()
        (store / key).write_bytes(data)
        return dict(mediaType=media, size=len(data), digest="sha256:" + key)

    manifest = read((store / "ref-alpine@latest").read_text())
    config = read(manifest["config"]["digest"])
    diff = hashlib.sha256()
    header = tarfile.TarInfo("large")
    header.size = size
    header.mode = 0o777
    tmp = store / "payload.gz"
    with gzip.open(tmp, "wb", compresslevel=0 if wide else 1) as out:
        def emit(data):
            diff.update(data)
            out.write(data)
        emit(header.tobuf(format=tarfile.USTAR_FORMAT))
        chunk = bytes(MIB)
        for _ in range(size // MIB):
            emit(chunk)
        emit(bytes(1024))
    compressed = hashlib.sha256()
    with tmp.open("rb") as src:
        for block in iter(lambda: src.read(MIB), b""):
            compressed.update(block)
    key = compressed.hexdigest()
    if wide:
        assert tmp.stat().st_size > 2**32
        print("compressed layer bytes", tmp.stat().st_size, flush=True)
    manifest["layers"].append(dict(mediaType="application/vnd.oci.image.layer.v1.tar+gzip",
                                   digest="sha256:" + key, size=tmp.stat().st_size))
    tmp.rename(store / key)
    config["rootfs"]["diff_ids"].append("sha256:" + diff.hexdigest())
    manifest["config"] = publish(config, "application/vnd.oci.image.config.v1+json")
    ref = publish(manifest, "application/vnd.oci.image.manifest.v1+json")
    (store / "ref-large@latest").write_text(ref["digest"])


def exercise(binary, home, wide):
    size = (4160 if wide else 2112) * MIB
    required = 16 if wide else 6
    if shutil.disk_usage(home).free < required * 1024 * MIB:
        raise RuntimeError(f"need {required} GiB free")
    env = {"HOME": str(home), "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}

    def run(*args):
        return subprocess.check_output(args, env=env, cwd=home, text=True, timeout=240)

    def wick(*args):
        return run(binary, *args)

    def docker(*args):
        return run("docker", "--context", "wick", *args)

    def guest(command):
        return docker("run", "--rm", "large", "sh", "-ec", command)

    try:
        wick("engine", "config", "--memory", "2G", "--root-disk", "8G")
        wick("run", "--rm", "alpine", "true")
        wick("engine", "stop")
        seed(home / ".wick/store", size, wide)
        wick("docker", "setup")
        print("starting large image", flush=True)
        check = f'test "$(stat -c %s /large)" = {size}'
        assert guest(check + '; echo changed > /large; cat /large') == "changed\n"
        assert guest(check + '; echo clean') == "clean\n"
        assert 7 * 1024 ** 3 < int(guest("stat -f -c %b /")) * 4096 <= 8 * 1024 ** 3
        docker("run", "-d", "--name", "retained", "large", "sleep", "120")
        docker("exec", "retained", "sh", "-c", "echo retained > /large")
        docker("restart", "-t", "1", "retained")
        assert docker("exec", "retained", "cat", "/large") == "retained\n"
        assert guest(check + '; echo isolated') == "isolated\n"
        docker("rm", "-f", "retained")
        print("large image, writable isolation and retained root passed", flush=True)
        wick("volume", "create", "saved")
        wick("run", "--rm", "-v", "saved:/data", "alpine", "sh", "-c", "echo persistent > /data/value")
        wick("engine", "restart")
        assert wick("run", "--rm", "-v", "saved:/data", "alpine", "cat", "/data/value") == "persistent\n"
        print("volume survived disk replacement")
    except Exception:
        print(wick("engine", "logs")[-1800:])
        raise
    finally:
        wick("engine", "stop")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--wide", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(args.binary.resolve(), Path(directory), args.wide)
