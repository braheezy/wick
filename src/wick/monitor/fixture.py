"""Build a non-root, offline Agent check fixture from a pinned Linux ARM64 layer."""
import gzip
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile
import urllib.request

# docker.io/datadog/agent:7.67.0, linux/arm64 manifest and sole layer.
MANIFEST = "a522919dde0e6b74f6d10231a1c7b2ad6f80f4c8c80b5498728ff6ac826067fc"
LAYER = "afc74e98c8933692c6bcc6bd274a72bd29316e81acb3f8a464777bc89f1be42b"
AGENT = "opt/datadog-agent/bin/agent/agent"
LIBS = "opt/datadog-agent/embedded/lib/"
SYSTEM = "usr/lib/aarch64-linux-gnu/"


def fetch(cache):
    cache.mkdir(parents=True, exist_ok=True)
    path = cache / LAYER
    if not path.exists():
        url = "https://auth.docker.io/token?service=registry.docker.io&scope=repository:datadog/agent:pull"
        token = json.load(urllib.request.urlopen(url, timeout=30))["token"]
        request = urllib.request.Request(
            "https://registry-1.docker.io/v2/datadog/agent/blobs/sha256:" + LAYER)
        request.add_unredirected_header("Authorization", "Bearer " + token)
        data = urllib.request.urlopen(request, timeout=180).read(286026091)
        if hashlib.sha256(data).hexdigest() != LAYER:
            raise ValueError("Agent layer digest mismatch")
        path.write_bytes(data)
    if hashlib.sha256(path.read_bytes()).hexdigest() != LAYER:
        raise ValueError("invalid Agent cache")
    return path


def blob(store, kind, data):
    digest = hashlib.sha256(data).hexdigest()
    (store / digest).write_bytes(data)
    return dict(mediaType="application/vnd.oci.image." + kind, size=len(data), digest="sha256:" + digest)


def build(cache, store):
    def add(name, data, mode=0o644):
        item = tarfile.TarInfo(name)
        item.size, item.mode = len(data), mode
        tar.addfile(item, io.BytesIO(data))

    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name in ("tmp", "run"):
            item = tarfile.TarInfo(name)
            item.mode, item.type = 0o1777, tarfile.DIRTYPE
            tar.addfile(item)
        link = tarfile.TarInfo("var/run")
        link.type, link.linkname = tarfile.SYMTYPE, "../run"
        tar.addfile(link)
        add("etc/passwd", b"nobody:x:65534:65534::/tmp:/bin/false\n")
        add("etc/group", b"nobody:x:65534:\n")
        add("etc/datadog-agent/datadog.yaml", b"""api_key: 00000000000000000000000000000000abcd
hostname: wick-test
run_path: /tmp
auth_token_file_path: /tmp/token
ipc_cert_file_path: /tmp/ipc_cert.pem
log_to_console: true
disable_file_logging: true
enable_payloads:
  series: false
  events: false
  service_checks: false
autoconfig_include_features: ["docker"]
docker_labels_as_tags:
  com.docker.compose.service: wick_service
  com.docker.compose.project: wick_project
""")
        add("etc/datadog-agent/conf.d/docker.d/conf.yaml", b"init_config: {}\ninstances:\n  - collect_events: false\n")
        add("etc/datadog-agent/conf.d/container.d/conf.yaml", b"init_config: {}\ninstances:\n  - {}\n")
        files = {"usr/bin/sleep": "bin/sleep", "usr/bin/cat": "bin/cat", "usr/bin/test": "bin/test",
                 AGENT: AGENT, LIBS+"libdd_sds_go.so": "lib/libdd_sds_go.so",
                 LIBS+"libdatadog-agent-rtloader.so.0.1.0": "lib/libdatadog-agent-rtloader.so.2"}
        for lib in ("libc.so.6", "libdl.so.2", "libresolv.so.2", "libpthread.so.0", "libm.so.6",
                    "libgcc_s.so.1", "ld-linux-aarch64.so.1", "libstdc++.so.6.0.33"):
            files[SYSTEM+lib] = "lib/" + lib.replace("6.0.33", "6")
        with tarfile.open(fetch(cache), "r|gz") as source:
            for entry in source:
                if entry.name in files and entry.isfile():
                    add(files.pop(entry.name), source.extractfile(entry).read(), 0o755)
        if files:
            raise ValueError(files)
    data = raw.getvalue()
    layer = blob(store, "layer.v1.tar+gzip", gzip.compress(data, compresslevel=1, mtime=0))
    config = dict(architecture="arm64", os="linux",
                  rootfs=dict(type="layers", diff_ids=["sha256:"+hashlib.sha256(data).hexdigest()]),
                  config=dict(Cmd=["/bin/sleep", "300"],
                              Env=["PATH=/opt/datadog-agent/bin/agent:/bin", "HOME=/tmp",
                                   "LD_LIBRARY_PATH=/lib", "DOCKER_HOST=unix:///var/run/docker.sock",
                                   "GOMAXPROCS=2"]))
    descriptor = blob(store, "config.v1+json", json.dumps(config).encode())
    manifest = dict(schemaVersion=2, config=descriptor, layers=[layer])
    image = blob(store, "manifest.v1+json", json.dumps(manifest).encode())
    (store / "ref-ddprobe@latest").write_text(image["digest"])


if __name__ == "__main__":
    build(Path(sys.argv[1]), Path(sys.argv[2]))
