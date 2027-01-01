"""Verify create/run --cidfile through the native CLI and a disposable engine socket."""
import json
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

CONTAINER_ID = b"a" * 64


def request(listener, route, status, payload=b""):
    conn, _ = listener.accept()
    conn.settimeout(5)
    with conn, conn.makefile("rb") as stream:
        assert stream.readline().split()[:2] == [b"POST", b"/v1.52" + route]
        headers = {}
        for line in stream:
            if line == b"\r\n":
                break
            key, value = line.split(b":", 1)
            headers[key.lower()] = value.strip()
        body = stream.read(int(headers[b"content-length"]))
        conn.sendall(b"HTTP/1.1 " + status + b"\r\nConnection: close\r\n\r\n" + payload)
    return body


def exercise(wick, home, listener):
    env = dict(HOME=str(home), DOCKER_HOST=f"unix://{home}/sock")
    cidfile = home / "container.cid"
    old = home / "old.cid"
    old.write_bytes(b"preserve")

    def command(*args):
        return [wick, *args]

    # An existing file or symlink must fail without sending a create request.
    link = home / "link.cid"
    link.symlink_to(old)
    dangling = home / "dangling.cid"
    dangling.symlink_to(home / "target")
    for path in (old, link, dangling, home / "missing" / "file"):
        result = subprocess.run(command("container", "run", "-d", "--cidfile", str(path),
                                        "alpine"), env=env, cwd=home, capture_output=True, timeout=5)
        assert result.returncode != 0, result
        assert not select.select([listener], [], [], 0)[0]
    assert old.read_bytes() == b"preserve" and link.is_symlink() and dangling.is_symlink()
    assert not (home / "target").exists()

    def run_case(args, detached=False, reject=False, start_fail=False, exit_code=0):
        with subprocess.Popen(command(*args), env=env, cwd=home,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                assert select.select([listener], [], [], 5)[0]
                assert cidfile.read_bytes() == b""
                body = request(listener, b"/containers/create", b"404 Not Found" if reject else
                               b"201 Created", b"" if reject else
                               json.dumps({"Id": CONTAINER_ID.decode()}).encode())
                config = json.loads(body)
                assert config["Cmd"] == ["echo", "--cidfile=guest"]
                assert b"container.cid" not in body and b"ContainerIDFile" not in body
                if not reject and "create" not in args:
                    prefix = b"/containers/" + CONTAINER_ID
                    if not detached:
                        assert select.select([listener], [], [], 5)[0]
                        assert cidfile.read_bytes() == CONTAINER_ID
                        request(listener, prefix + b"/attach?stream=1&stdout=1&stderr=1",
                                b"101 Switching Protocols")
                        condition = b"removed" if "--rm" in args else b"next-exit"
                        request(listener, prefix + b"/wait?condition=" + condition,
                                b"200 OK", json.dumps({"StatusCode": exit_code}).encode())
                    assert select.select([listener], [], [], 5)[0]
                    assert cidfile.read_bytes() == CONTAINER_ID
                    request(listener, prefix + b"/start", b"500 Error" if start_fail else
                            b"204 No Content")
                stdout, stderr = child.communicate(timeout=5)
                if reject:
                    assert child.returncode != 0 and not cidfile.exists(), (stdout, stderr)
                else:
                    assert cidfile.read_bytes() == CONTAINER_ID
                    if start_fail:
                        assert child.returncode != 0, (stdout, stderr)
                    else:
                        assert child.returncode == exit_code, (stdout, stderr)
                        assert stdout == (CONTAINER_ID + b"\n" if detached else b""), stdout
                    cidfile.unlink()
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()

    guest = ("alpine", "echo", "--cidfile=guest")
    for topic in (("create",), ("container", "create")):
        run_case((*topic, "--cidfile=container.cid", *guest), detached=True)
        run_case((*topic, "--pull=never", "--cidfile=container.cid", *guest), reject=True)
    run_case(("container", "run", "-d", "--cidfile=old.cid", "--cidfile", "container.cid", *guest),
             detached=True)
    run_case(("run", "--rm", "--cidfile=container.cid", *guest), exit_code=7)
    run_case(("container", "run", "--cidfile", str(cidfile), *guest))
    run_case(("run", "--rm", "--pull=never", "--cidfile", str(cidfile), *guest), reject=True)
    run_case(("run", "-d", "--pull=never", "--cidfile", str(cidfile), *guest),
             detached=True, reject=True)
    run_case(("run", "-d", "--cidfile", str(cidfile), *guest), detached=True, start_fail=True)
    assert old.read_bytes() == b"preserve"


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as server:
        home = Path(directory)
        server.bind(str(home / "sock"))
        server.settimeout(5)
        server.listen()
        exercise(Path(sys.argv[1]).resolve(), home, server)
    print("CID file creation, timing, aliases, foreground, detached, failures and exclusive access passed")
