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

    def upload(body, path="/tmp", missing=0):
        with socket.socket(socket.AF_UNIX) as conn:
            conn.settimeout(6)
            conn.connect(str(home / ".wick/docker.sock"))
            conn.sendall((f"PUT /v1.52/containers/test/archive?path={path} HTTP/1.1\r\n"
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
        run("cp", tree / "nested/file", "test:/tmp/data")
        run("start", "test")
        assert run("exec", "test", "cat", "/tmp/data") == "hello"
        run("rm", "-f", "test")
    except Exception:
        print(run("engine", "logs")[-1500:])
        raise
    finally:
        run("engine", "stop")
