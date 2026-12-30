"""Exercise archive copy routing and host extraction against a disposable socket."""
import base64
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    address = str(home / "docker.sock")
    env = dict(HOME=tmp, PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{address}")
    source = home / "source"
    source.write_bytes(b"archive contents")
    source_stat = source.stat()
    records = []

    def tar_bytes(uid, gid):
        result = io.BytesIO()
        with tarfile.open(fileobj=result, mode="w", format=tarfile.PAX_FORMAT) as tar:
            item = tarfile.TarInfo("file")
            item.uid, item.gid = uid, gid
            item.mode = 0o644
            item.size = 7
            item.pax_headers = {"uid": str(uid), "gid": str(gid)}
            tar.addfile(item, io.BytesIO(b"payload"))
        return result.getvalue()

    same_owner = tar_bytes(source_stat.st_uid, source_stat.st_gid)
    foreign_owner = tar_bytes(12345, 23456)
    metadata = base64.b64encode(json.dumps({"mode": 1 << 31}).encode())

    def serve(listener):
        while True:
            try:
                conn, _ = listener.accept()
            except OSError:
                return
            with conn, conn.makefile("rb") as request:
                method, route, _ = request.readline().decode().split()
                headers = {}
                for line in request:
                    if line == b"\r\n":
                        break
                    key, value = line.decode().split(":", 1)
                    headers[key.lower()] = value.strip()
                body = request.read(int(headers.get("content-length", 0)))
                query = parse_qs(urlsplit(route).query)
                records.append((method, query, body))
                response = b""
                if method == "GET":
                    response = foreign_owner if query["path"] == ["/foreign"] else same_owner
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n"
                             b"X-Docker-Container-Path-Stat: " + metadata + b"\r\n"
                             + f"Content-Length: {len(response)}\r\n\r\n".encode() + response)

    def run(*args, data=None, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, input=data,
                                capture_output=True, timeout=10)
        assert (result.returncode != 0) == fail, (args, result)
        return result.stdout

    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(address)
        listener.listen()
        worker = threading.Thread(target=serve, args=(listener,), daemon=True)
        worker.start()
        for args, preserve in ((["container", "cp", "--archive"], True),
                               (["cp", "-a"], True),
                               (["cp", "--archive=false"], False),
                               (["cp"], False)):
            run(*args, "source", "test:/dest")
            method, query, body = records[-1]
            assert method == "PUT" and query["path"] == ["/dest"]
            assert query.get("copyUIDGID") == (["1"] if preserve else None)
            with tarfile.open(fileobj=io.BytesIO(body)) as tar:
                item = tar.getmember("source")
                assert (item.uid, item.gid) == (source_stat.st_uid, source_stat.st_gid)
                assert tar.extractfile(item).read() == source.read_bytes()
        run("container", "cp", "-", "test:/dest", "--archive", data=foreign_owner)
        assert records[-1][1]["copyUIDGID"] == ["1"] and records[-1][2] == foreign_owner
        run("container", "cp", "--archive", "test:/same", "received")
        received = home / "received"
        assert received.read_bytes() == b"payload"
        assert (received.stat().st_uid, received.stat().st_gid) == (source_stat.st_uid, source_stat.st_gid)
        run("cp", "--archive=false", "test:/foreign", "ordinary")
        assert (home / "ordinary").stat().st_uid == os.getuid()
        if os.geteuid() != 0:
            received.write_bytes(b"keep old")
            run("cp", "-a", "test:/foreign", "received", fail=True)
            assert received.read_bytes() == b"keep old"
        assert run("cp", "-a", "test:/foreign", "-") == foreign_owner
        count = len(records)
        run("container", "cp", "--archive=invalid", "source", "test:/dest", fail=True)
        assert len(records) == count
print("Archive flag routing, numeric tar metadata and host ownership checked")
