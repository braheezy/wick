"""Offline OCI v1.1.1 image. Two USTAR layers and an ARM64 test command."""
import gzip
import hashlib
import io
import json
from pathlib import Path
import tarfile


def seed(store, program, copyup=False):
    def blob(data, media):
        key = hashlib.sha256(data).hexdigest()
        (store / key).write_bytes(data)
        return dict(mediaType="application/vnd.oci.image." + media,
                    digest="sha256:" + key, size=len(data))

    def metadata(value, media):
        return blob(json.dumps(value, sort_keys=True).encode(), media)

    layers, diffs = [], []
    for entries in (
        [("work", None), ("work/data", b"lower"), ("work/removed", b"gone"),
         ("work/opaque/lower", b"gone"), ("bin/test", Path(program).read_bytes()),
         ("bin/check", "test")],
        [("work/opaque/upper", b"keep"), ("work/opaque/.wh..wh..opq", b""),
         ("work/.wh.removed", b""), ("work/data", b"upper")],
    ):
        if copyup and not layers:
            entries.append(("work/payload", bytes(4 * 1024 * 1024)))
        raw = io.BytesIO()
        with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for name, data in entries:
                entry = tarfile.TarInfo(name)
                if data is None:
                    entry.type, entry.mode = tarfile.DIRTYPE, 0o777
                elif isinstance(data, str):
                    entry.type, entry.linkname = tarfile.SYMTYPE, data
                else:
                    entry.size = len(data)
                    entry.mode = 0o755 if name.startswith("bin/") else 0o644
                    if name == "work/payload":
                        entry.mode = 0o666
                tar.addfile(entry, io.BytesIO(data) if isinstance(data, bytes) else None)
        diffs.append("sha256:" + hashlib.sha256(raw.getvalue()).hexdigest())
        layers.append(blob(gzip.compress(raw.getvalue(), mtime=0), "layer.v1.tar+gzip"))
    for name, entrypoint in (("wick-test", "check"), ("wick-missing", "/missing")):
        defaults = dict(Entrypoint=[entrypoint], Cmd=["default"], Env=["PATH=/bin"],
                        WorkingDir="/work")
        config = metadata(dict(architecture="arm64", os="linux", config=defaults,
                               rootfs=dict(type="layers", diff_ids=diffs)), "config.v1+json")
        manifest = metadata(dict(schemaVersion=2, config=config, layers=layers), "manifest.v1+json")
        (store / f"ref-{name}@latest").write_text(manifest["digest"])
