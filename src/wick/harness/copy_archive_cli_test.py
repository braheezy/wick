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
    (home / "link").symlink_to("source")
    (home / "dir").mkdir()
    (home / "dir/file").write_bytes(b"nested")
    (home / "dir-link").symlink_to("dir", target_is_directory=True)
    (home / "dangling").symlink_to("missing")
    (home / "cycle").symlink_to("cycle")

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
    result = io.BytesIO()
    with tarfile.open(fileobj=result, mode="w") as tar:
        item = tarfile.TarInfo("dir")
        item.type = tarfile.DIRTYPE
        item.mode = 0o755
        tar.addfile(item)
        item = tarfile.TarInfo("dir/file")
        item.size = 6
        tar.addfile(item, io.BytesIO(b"nested"))
    directory_archive = result.getvalue()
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
                stat = metadata
                links = {"/alias": "file", "/dir-alias": "/dir", "/bad-alias": "/wrong"}
                remote = query["path"][0]
                if remote == "/missing":
                    conn.sendall(b"HTTP/1.1 404 Not Found\r\nConnection: close\r\n"
                                 b"Content-Length: 0\r\n\r\n")
                    continue
                if method == "HEAD" and remote in links:
                    stat = base64.b64encode(json.dumps(
                        {"mode": 1 << 27, "linkTarget": links[remote]}).encode())
                if method == "GET":
                    response = {"/foreign": foreign_owner,
                                "/dir": directory_archive}.get(remote, same_owner)
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n"
                             b"X-Docker-Container-Path-Stat: " + stat + b"\r\n"
                             + f"Content-Length: {len(response)}\r\n\r\n".encode() + response)

    def run(*args, data=None, fail=False, quiet=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, input=data,
                                capture_output=True, timeout=10)
        assert (result.returncode != 0) == fail, (args, result)
        if quiet:
            assert bool(result.stderr) == fail, (args, result)
        return result.stdout

    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(address)
        listener.listen()
        worker = threading.Thread(target=serve, args=(listener,), daemon=True)
        worker.start()
        # Quiet is a client output option. Archive requests and bytes stay identical.
        for command in (("cp",), ("container", "cp")):
            for flag in ("--quiet", "-q"):
                assert run(*command, flag, "source", "test:/dest", quiet=True) == b""
        method, query, body = records[-1]
        assert method == "PUT" and query == {"path": ["/dest"]}
        with tarfile.open(fileobj=io.BytesIO(body)) as tar:
            assert tar.extractfile("source").read() == source.read_bytes()
        assert run("cp", "-q", "test:/same", "quiet-received", quiet=True) == b""
        assert (home / "quiet-received").read_bytes() == b"payload"
        assert run("container", "cp", "test:/same", "-", "--quiet=true", quiet=True) == same_owner
        assert run("cp", "-aq", "-", "test:/dest", data=foreign_owner, quiet=True) == b""
        assert records[-1] == ("PUT", {"path": ["/dest"], "copyUIDGID": ["1"]}, foreign_owner)
        assert run("cp", "-q", "test:/missing", "quiet-missing", fail=True, quiet=True) == b""
        assert not (home / "quiet-missing").exists()
        count = len(records)
        for flag in ("--quiet=invalid", "--quiet=false"):
            run("container", "cp", flag, "source", "test:/dest", fail=True)
            assert len(records) == count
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
        for flag in ("--follow-link", "-L", "--follow-link=true"):
            run("container", "cp", flag, "link", "test:/dest")
            with tarfile.open(fileobj=io.BytesIO(records[-1][2])) as tar:
                item = tar.getmember("link")
                assert item.isfile() and tar.extractfile(item).read() == source.read_bytes()
        run("cp", "-aL", "link", "test:/dest")
        assert records[-1][1]["copyUIDGID"] == ["1"]
        run("cp", "-L", "-", "test:/dest", data=same_owner)
        assert records[-1][2] == same_owner
        run("cp", "-L", "source", "test:/alias", fail=True)
        assert records[-1][0] == "HEAD"
        run("cp", "-L", "dir-link", "test:/dest")
        with tarfile.open(fileobj=io.BytesIO(records[-1][2])) as tar:
            assert tar.getmember("dir-link").isdir()
            assert tar.extractfile("dir-link/file").read() == b"nested"
        for args in (("--follow-link=false", "link"), ("-L", "dangling"), ("-L", "cycle")):
            run("cp", *args, "test:/dest", fail=True)
            assert records[-1][0] == "HEAD"
        output = home / "output"
        output.mkdir()
        run("container", "cp", "-L", "test:/alias", "output")
        assert (output / "alias").read_bytes() == b"payload"
        assert not (output / "file").exists()
        assert [(method, query["path"]) for method, query, _ in records[-3:]] == [
            ("HEAD", ["/alias"]), ("HEAD", ["/file"]), ("GET", ["/file"])]
        assert run("cp", "-L", "test:/alias", "-") == same_owner
        run("cp", "-L", "test:/dir-alias", "output")
        assert (output / "dir-alias/file").read_bytes() == b"nested"
        run("cp", "-L", "test:/dir-alias", "renamed")
        assert (home / "renamed/file").read_bytes() == b"nested"
        run("cp", "-L", "test:/bad-alias", "output", fail=True)
        assert not (output / "bad-alias").exists() and not (output / "file").exists()
        run("container", "cp", "--follow-link=false", "test:/alias", "ordinary")
        assert records[-1][0] == "GET" and records[-1][1]["path"] == ["/alias"]
        count = len(records)
        run("cp", "--follow-link=invalid", "link", "test:/dest", fail=True)
        assert len(records) == count
        run("container", "cp", "--archive=invalid", "source", "test:/dest", fail=True)
        assert len(records) == count
print("Archive routing, source links, numeric tar metadata and host ownership checked")
