"""Prune acceptance. Supply an empty disposable pool, its store, stage and an Alpine tar."""
import http.client
import io
import json
from pathlib import Path
import socket
import subprocess
import sys
import tarfile
import time


def run(path, store, stage, archive):
    def api(method, route, expected=200):
        with socket.socket(socket.AF_UNIX) as peer:
            peer.settimeout(10)
            peer.connect(path)
            peer.sendall(f"{method} {route} HTTP/1.1\r\nHost: wick\r\nContent-Length: 0\r\n\r\n".encode())
            with http.client.HTTPResponse(peer) as reply:
                reply.begin()
                data = reply.read()
                assert reply.status == expected, (reply.status, data)
                return json.loads(data)

    def cli(*args, data=None):
        return subprocess.check_output(["docker", "-H", "unix://" + path, *args],
                                       input=data, timeout=30)

    def usage():
        return api("GET", "/wick/images/usage")

    def df():
        response = api("GET", "/system/df?verbose=1")
        summary = api("GET", "/system/df")
        for kind in ("ImageUsage", "VolumeUsage", "ContainerUsage"):
            assert summary[kind] == dict(response[kind], Items=[])
        return response["ImageUsage"], response["ContainerUsage"]

    def disk():
        blobs = sum(p.stat().st_size for p in store.iterdir() if len(p.name) == 64)
        return blobs + sum(p.stat().st_size for p in stage.glob("wick-base*"))

    # Never run an all-images test against a prepopulated socket.
    if any(store.iterdir()) or any(stage.iterdir()) or any(usage().values()):
        raise RuntimeError("expected fresh empty store and stage")
    if api("GET", "/wick/compose/v1")["containers"]:
        raise RuntimeError("expected an idle Wick pool")

    assert df()[0]["TotalSize"] == 0
    api("GET", "/system/df?verbose=bad", 400)
    # Build two configs over exactly the same compressed layers.
    with tarfile.open(archive) as tar:
        record, = json.load(tar.extractfile("manifest.json"))
        config = json.load(tar.extractfile(record["Config"]))
        layers = [(name, tar.extractfile(name).read()) for name in record["Layers"]]

    def load(tag, version):
        raw = io.BytesIO()
        cfg = dict(config, config=dict(config["config"], Cmd=["echo", version]))
        manifest = dict(record, Config="config.json", RepoTags=[tag])
        with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for name, data in [("manifest.json", json.dumps([manifest]).encode()),
                               ("config.json", json.dumps(cfg).encode()), *layers]:
                item = tarfile.TarInfo(name)
                item.size = len(data)
                tar.addfile(item, io.BytesIO(data))
        cli("load", data=raw.getvalue())

    tag = "prune/app:dev"
    load(tag, "one")
    unpinned, _ = df()
    assert unpinned["Reclaimable"] == unpinned["TotalSize"] > 0
    cli("create", "--name", "held", tag, "sleep", "90")
    pinned, created = df()
    assert pinned["ActiveCount"] == 1 and pinned["Reclaimable"] == 0
    assert created["Items"][0]["State"] == "created"
    first = disk()
    assert first and usage()["UnusedBytes"] == 0
    cli("image", "prune", "-af")
    cli("start", "held")
    load("prune/spare:dev", "two")
    cli("tag", "prune/spare:dev", "spare")
    both, running = df()
    assert running["ActiveCount"] == 1
    assert both["TotalCount"] == 2 and both["ActiveCount"] == 1
    live, spare = sorted(both["Items"], key=lambda row: -row["Containers"])
    shared = sum(len(data) for _, data in layers)
    assert live["SharedSize"] == spare["SharedSize"] == shared
    assert len(spare["RepoTags"]) == 2
    assert both["Reclaimable"] == spare["Size"] - shared
    assert both["TotalSize"] == live["Size"] + both["Reclaimable"]
    assert b"held" in cli("system", "df", "-v")
    assert b"Images" in cli("system", "df", "--format", "json")
    before = disk()
    estimate = usage()
    assert estimate["UnusedBytes"] == before - first > 0
    assert estimate["UnusedReferences"] == 2
    assert api("POST", "/images/prune")["SpaceReclaimed"] == 0
    assert disk() == before
    api("POST", "/images/prune?filters=%7B%22label%22%3A%7B%7D%7D", 400)
    assert disk() == before
    cli("image", "prune", "-af")
    assert disk() == first and usage()["References"] == 1
    assert df()[0] == pinned
    assert cli("exec", "held", "echo", "live") == b"live\n"

    # Replacing the last tag leaves the old container as the sole pin.
    load(tag, "two")
    cli("kill", "held")
    cli("wait", "held")
    cli("image", "prune", "-af")
    assert disk() == first and usage()["References"] == 0
    retained, stopped = df()
    assert retained["ActiveCount"] == 1 and retained["Items"][0]["RepoTags"] == []
    assert stopped["ActiveCount"] == 0 and stopped["Items"][0]["State"] == "exited"
    cli("rm", "held")
    assert df()[0]["TotalCount"] == 0
    assert usage()["DanglingBytes"] == first
    report = api("POST", "/images/prune")
    assert report["SpaceReclaimed"] == first and not disk()
    assert api("POST", "/images/prune")["SpaceReclaimed"] == 0

    load(tag, "one")
    assert cli("run", "--rm", "--pull", "never", tag) == b"one\n"
    with socket.socket(socket.AF_UNIX) as slow:
        slow.connect(path)
        slow.sendall(b"POST /images/load HTTP/1.1\r\nHost: wick\r\n"
                     b"Transfer-Encoding: chunked\r\n\r\n1000\r\npartial")
        time.sleep(.05)
        api("POST", "/images/prune", 409)
    for _ in range(100):
        try:
            usage()
            break
        except AssertionError:
            time.sleep(.01)
    else:
        raise RuntimeError("transfer did not drain")
    cli("tag", tag, "alias")
    before = disk()
    assert b"Untagged:" in cli("rmi", "alias")
    assert disk() == before > 0
    assert b"Deleted:" in cli("rmi", tag)
    assert not disk() and not any(usage().values())
    assert api("POST", "/images/prune")["SpaceReclaimed"] == 0
    print(f"verified shared layers, pins, retag, retry and transfer conflict, reclaimed {first} bytes")


if __name__ == "__main__":
    run(sys.argv[1], *map(Path, sys.argv[2:]))
