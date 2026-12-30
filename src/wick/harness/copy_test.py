"""Exercise Engine archive endpoints via the real CLI in a disposable VM."""
import io
import os
import socket
import tarfile
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def upload(body, path="/tmp", missing=0, options=""):
        with socket.socket(socket.AF_UNIX) as conn:
            conn.settimeout(6)
            conn.connect(str(home / ".wick/docker.sock"))
            conn.sendall((f"PUT /v1.52/containers/test/archive?path={path}{options} HTTP/1.1\r\n"
                          f"Host: localhost\r\nContent-Length: {len(body)+missing}\r\n"
                          "Connection: close\r\n\r\n").encode() + body)
            if missing:
                assert "test" in run("ps")
                conn.shutdown(socket.SHUT_WR)
            with conn.makefile("rb") as response:
                return response.readline(256).split()[1]

    def archive(*names):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for name in names:
                item = tarfile.TarInfo(name)
                if name == ".":
                    item.type = tarfile.DIRTYPE
                tar.addfile(item)
        return data.getvalue()

    try:
        run("run", "-d", "--name", "test", "alpine", "sleep", "300")
        src = home / "sample space"
        src.write_bytes(os.urandom(300123))
        run("cp", src, "test:/tmp/data")
        run("cp", "test:/tmp/data", "roundtrip")
        assert src.read_bytes() == (home / "roundtrip").read_bytes()
        tree = home / "tree"
        (tree / "nested").mkdir(parents=True)
        (tree / "nested/file").write_text("hello")
        run("cp", tree, "test:/tmp")
        assert run("exec", "test", "cat", "/tmp/tree/nested/file") == "hello"
        run("cp", "test:/tmp/tree", "result")
        assert (home / "result/nested/file").read_text() == "hello"
        # Archive copies preserve both numeric IDs; ordinary copies use root in the guest.
        run("container", "cp", "--archive", tree, "test:/tmp/preserved")
        for local, remote in ((tree, "/tmp/preserved"),
                              (tree / "nested/file", "/tmp/preserved/nested/file")):
            stat = local.stat()
            expected = f"{stat.st_uid}:{stat.st_gid}"
            assert run("exec", "test", "stat", "-c", "%u:%g", remote).strip() == expected
        run("cp", "--archive=false", src, "test:/tmp/default-owner")
        assert run("exec", "test", "stat", "-c", "%u:%g", "/tmp/default-owner").strip() == "0:0"
        docker = ["docker", "--host", f"unix://{home / '.wick/docker.sock'}"]
        subprocess.run([*docker, "container", "cp", "--archive", src, "test:/tmp/stock-owner"],
                       cwd=tmp, env=env, timeout=45, check=True, capture_output=True)
        assert run("exec", "test", "stat", "-c", "%u:%g", "/tmp/stock-owner").strip() == f"{src.stat().st_uid}:{src.stat().st_gid}"
        run("cp", "-a", "test:/tmp/preserved", "owned-result")
        copied = home / "owned-result/nested/file"
        assert copied.read_text() == "hello"
        assert (copied.stat().st_uid, copied.stat().st_gid) == (os.getuid(), (tree / "nested/file").stat().st_gid)
        assert upload(archive("never-write"), options="&copyUIDGID=invalid") == b"400"
        run("exec", "test", "test", "!", "-e", "/tmp/never-write")
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w", format=tarfile.PAX_FORMAT) as tar:
            item = tarfile.TarInfo("different-owner")
            item.uid, item.gid, item.mode = 12345, 23456, 0o644
            item.pax_headers = {"uid": "12345", "gid": "23456"}
            tar.addfile(item)
        assert upload(data.getvalue(), options="&copyUIDGID=true") == b"200"
        assert run("exec", "test", "stat", "-c", "%u:%g", "/tmp/different-owner").strip() == "12345:23456"
        result = subprocess.check_output([binary, "container", "cp", "-a",
                                          "test:/tmp/different-owner", "-"], cwd=tmp, env=env, timeout=45)
        with tarfile.open(fileobj=io.BytesIO(result)) as tar:
            item = tar.getmember("different-owner")
            assert (item.uid, item.gid) == (12345, 23456)
        (home / "local-link").symlink_to(src.name)
        run("container", "cp", "-L", "local-link", "test:/tmp")
        assert run("exec", "test", "test", "-f", "/tmp/local-link") == ""
        run("exec", "test", "ln", "-s", "data", "/tmp/relative-link")
        run("exec", "test", "ln", "-s", "/tmp/relative-link", "/tmp/absolute-link")
        run("exec", "test", "ln", "-s", "tree", "/tmp/tree-link")
        run("exec", "test", "ln", "-s", "missing", "/tmp/dangling")
        run("exec", "test", "ln", "-s", "cycle", "/tmp/cycle")
        (home / "links").mkdir()
        run("container", "cp", "--follow-link", "test:/tmp/absolute-link", "links")
        assert (home / "links/absolute-link").read_bytes() == src.read_bytes()
        subprocess.run([*docker, "container", "cp", "-L", "test:/tmp/absolute-link",
                        "stock-link"], cwd=tmp, env=env, timeout=45,
                       check=True, capture_output=True)
        assert (home / "stock-link").read_bytes() == src.read_bytes()
        run("cp", "-L", "test:/tmp/tree-link", "links")
        assert (home / "links/tree-link/nested/file").read_text() == "hello"
        run("cp", "-L", "test:/tmp/tree-link/nested/file", "through-link")
        assert (home / "through-link").read_text() == "hello"
        for link in ("dangling", "cycle"):
            run("cp", "-L", f"test:/tmp/{link}", "failed-link", fail=True)
            assert not (home / "failed-link").exists()
        run("cp", "--follow-link=false", "test:/tmp/relative-link", "failed-link", fail=True)
        run("cp", "-L", src, "test:/tmp/relative-link", fail=True)
        assert run("exec", "test", "readlink", "/tmp/relative-link").strip() == "data"
        run("cp", "test:/missing", "missing", fail=True)
        assert upload(b"x" * 1024) == b"400"
        assert upload(archive("would-write", "../escape")) == b"400"
        run("exec", "test", "ln", "-s", "/tmp", "/tmp/link")
        assert upload(archive("would-write"), "/tmp/link") in (b"400", b"404")
        assert upload(archive("would-write"), missing=1024) == b"400"
        run("exec", "test", "test", "!", "-e", "/tmp/would-write")
        assert upload(archive(*(["limit"] * 4097))) == b"400"
        run("exec", "test", "test", "!", "-e", "/tmp/limit")
        assert upload(archive(*(["."] * 4095 + ["limit"]))) == b"200"
        run("exec", "test", "test", "-f", "/tmp/limit")
        run("stop", "-t", "1", "test")
        run("cp", "test:/tmp/data", "stopped")
        assert src.read_bytes() == (home / "stopped").read_bytes()
        run("cp", "-L", "test:/tmp/absolute-link", "stopped-link")
        assert src.read_bytes() == (home / "stopped-link").read_bytes()
        run("cp", "--archive", tree / "nested/file", "test:/tmp/data")
        run("start", "test")
        assert run("exec", "test", "cat", "/tmp/data") == "hello"
        expected = (tree / "nested/file").stat()
        assert run("exec", "test", "stat", "-c", "%u:%g", "/tmp/data").strip() == f"{expected.st_uid}:{expected.st_gid}"
        run("rm", "-f", "test")
    except Exception:
        print(run("engine", "logs")[-1500:])
        raise
    finally:
        run("engine", "stop")
