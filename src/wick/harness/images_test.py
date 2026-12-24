"""Stock Docker CLI and direct API probe. Use a disposable Wick pool only."""
import gzip
import hashlib
import io
import json
from pathlib import Path
import socket
from statistics import median
import subprocess
import sys
import tarfile
from time import perf_counter_ns


def main(path):
    def cli(*args, data=None):
        return subprocess.run(["docker", "-H", "unix://" + path, *args], input=data,
                              check=True, stdout=subprocess.PIPE, timeout=45).stdout

    def request(route):
        with socket.socket(socket.AF_UNIX) as peer:
            peer.settimeout(5)
            peer.connect(path)
            peer.sendall(f"GET {route} HTTP/1.1\r\nHost: wick\r\n\r\n".encode())
            response = peer.makefile("rb").read()
            assert response.startswith(b"HTTP/1.1 200"), response[:200]
            return response.split(b"\r\n\r\n", 1)[1]

    request("/wick/compose/v1")
    cli("pull", "alpine")
    tag = "wick-probe/local:dev"
    if cli("images", "-q", tag).strip():
        raise RuntimeError(f"test tag {tag} already exists")
    cli("tag", "alpine", tag)
    image = json.loads(cli("image", "inspect", tag))[0]
    short = image["Id"][7:19]
    assert cli("images", "-q", tag).strip().decode() == short
    saved = cli("save", tag)
    cli("rmi", tag)
    assert not cli("images", "-q", tag).strip()
    cli("load", data=saved)
    assert json.loads(cli("image", "inspect", tag))[0]["Id"] == image["Id"]
    for ref in (tag, short, image["Id"]):
        assert cli("run", "--pull", "never", "--rm", ref, "echo", "loaded") == b"loaded\n"

    # Independent, uncompressed Docker archive with no registry provenance.
    with tarfile.open(fileobj=io.BytesIO(saved)) as tar:
        record, = json.load(tar.extractfile("manifest.json"))
        config = tar.extractfile(record["Config"]).read()
        layers = [tar.extractfile(name).read() for name in record["Layers"]]
    layers = [gzip.decompress(layer) if layer.startswith(b"\x1f\x8b") else layer
              for layer in layers]
    assert ["sha256:" + hashlib.sha256(layer).hexdigest() for layer in layers] == image["RootFS"]["Layers"]
    record.update(Config="config.json", Layers=[f"{i}/layer.tar" for i in range(len(layers))])
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in [("manifest.json", json.dumps([record]).encode()),
                           ("config.json", config), *zip(record["Layers"], layers)]:
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
    cli("load", data=raw.getvalue())
    assert cli("run", "--rm", "--pull", "never", tag, "echo", "raw") == b"raw\n"

    # A stalled archive must leave the pool responsive and the old tag usable.
    with socket.socket(socket.AF_UNIX) as slow:
        slow.connect(path)
        slow.sendall(b"POST /images/load HTTP/1.1\r\nHost: wick\r\n"
                     b"Transfer-Encoding: chunked\r\n\r\n1000\r\npartial")
        assert cli("run", "--rm", "--pull", "never", tag, "echo", "live") == b"live\n"
    for route in ("/images/json", f"/images/{tag}/json"):
        samples = []
        for _ in range(33):
            start = perf_counter_ns()
            data = request(route)
            samples.append((perf_counter_ns() - start) / 1e6)
            assert json.loads(data)
        results = sorted(samples[3:])
        print(route, f"median={median(results):.3f} ms p95={results[28]:.3f} ms")
    cli("rmi", tag)
    assert not cli("images", "-q", tag).strip()
    print("verified image ID, tags, gzip and plain layers, streaming and sibling progress")


if __name__ == "__main__":
    main(str(Path(sys.argv[1]).absolute()))
