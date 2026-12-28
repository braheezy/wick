"""Package pinned guest kernels and their corresponding Linux sources separately."""
import hashlib
from pathlib import Path
import sys
import tarfile


def bundle(output, files):
    with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as archive:
        for path, name in files:
            info = tarfile.TarInfo(name)
            info.size = path.stat().st_size
            with path.open("rb") as data:
                archive.addfile(info, data)


if __name__ == "__main__":
    inputs, dist = map(Path, sys.argv[1:])
    dist.mkdir(exist_ok=True)
    kernels = dist / "wick-kernels-arm64.tar"
    bundle(kernels, [(inputs / "wick-linux-stream", "Image"),
                     (inputs / "wick-linux-builder", "builder.Image")])
    pin = Path("guest/kernel/bundle.sha256").read_text().split()[0]
    if hashlib.sha256(kernels.read_bytes()).hexdigest() != pin:
        raise ValueError("Kernel bundle differs from guest/kernel/bundle.sha256")
    sources = ["linux-7.4.tar.xz", "LICENSE.linux", "stream.config", "builder.config"]
    files = [(inputs / name, name) for name in sources]
    for name in ("Dockerfile", "packages.sha256", "wisp.config", "builder.config",
                 "ctime.sed", "generation.h", "generation.sed", "filemap.sed",
                 "stream.sha256", "builder.sha256", "bundle.sha256"):
        path = Path("guest/kernel") / name
        files.append((path, str(path)))
    for name in ("kernels.sh", "bundle.py"):
        path = Path(".github/homebrew") / name
        files.append((path, str(path)))
    bundle(dist / "wick-linux-source.tar", files)
