"""Script BuildKit Solve trailers on a disposable Unix socket, without a VM."""
from pathlib import Path
import socket
import subprocess
import sys
import tempfile


# RFC 9113 §4.1 frames and RFC 7541 §6.2.2 literal headers.
def frame(kind, flags, stream, data):
    return (len(data).to_bytes(3, "big") + bytes([kind, flags]) +
            stream.to_bytes(4, "big") + data)


def header(key, value):
    assert max(len(key), len(value)) < 127
    return b"\0" + bytes([len(key)]) + key + bytes([len(value)]) + value


def respond(conn, code, running):
    conn.settimeout(5)
    with conn.makefile("rb") as source:
        assert source.read(24).startswith(b"PRI * HTTP/2.0")
        for _ in range(32):
            head = source.read(9)
            assert len(head) == 9
            source.read(int.from_bytes(head[:3], "big"))
            if head[3] == 0 and head[8] == 5 and head[4] & 1:
                break
        else:
            raise AssertionError("missing status request")
        reply = frame(4, 0, 0, b"")
        if code:
            message = (b"unexpected status from HEAD request to https://example.org/v2/library/node/manifests/lts-slim: "
                       + str(code).encode())
            # BuildKit v0.26.2 control.proto StatusResponse.vertexes[0].name
            name = b"[1/2] RUN false" if running else b"[internal] load metadata for example.org/node"
            vertex = bytes([26, len(name)]) + name
            row = bytes([10, len(vertex)]) + vertex
            reply += frame(1, 4, 5, b"\x88") + frame(0, 0, 5, b"\0" + len(row).to_bytes(4, "big") + row)
            reply += frame(1, 5, 3, b"\x88" + header(b"grpc-status", b"2") +
                           header(b"grpc-message", message))
        else:
            ok = header(b"grpc-status", b"0")
            reply += frame(1, 4, 3, b"\x88") + frame(0, 0, 3, bytes(5))
            # BuildKit v0.26.2 control.proto StatusResponse.vertexes[0].name
            name = b"[1/2] RUN false" if running else b"[internal] load metadata for example.org/node"
            vertex = bytes([26, len(name)]) + name
            row = bytes([10, len(vertex)]) + vertex
            reply += frame(1, 4, 5, b"\x88") + frame(0, 0, 5, b"\0" + len(row).to_bytes(4, "big") + row)
            reply += frame(1, 5, 3, ok) + frame(1, 5, 5, b"\x88" + ok)
        conn.sendall(reply)


def check(binary, codes, retries=None, running=False):
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, socket.socket(socket.AF_UNIX) as sock:
        address = tmp + "/builder.sock"
        sock.bind(address)
        sock.listen()
        sock.settimeout(5)
        env = dict(HOME=tmp, DOCKER_HOST="unix://" + tmp + "/unused.sock",
                   BUILDKIT_HOST="unix://" + address)
        if retries is not None:
            env["WICK_BUILD_RETRIES"] = str(retries)
        Path(tmp, "Dockerfile").write_text("FROM node:lts-slim\n")
        with subprocess.Popen([binary, "buildx", "build", "--output=type=cacheonly", "."],
                              cwd=tmp, env=env, stderr=subprocess.PIPE, text=True) as proc:
            try:
                for code in codes:
                    conn, _ = sock.accept()
                    with conn:
                        respond(conn, code, running)
                _, err = proc.communicate(timeout=4)
            except Exception:
                proc.kill()
                print(proc.communicate()[1])
                raise
            assert (proc.returncode == 0) == (codes[-1] == 0), err
            assert err.count("Retrying build") == len(codes) - 1, err


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve()
    check(binary, [502, 503, 0])
    check(binary, [504, 504], 1)
    check(binary, [502], 0)
    check(binary, [401])
    check(binary, [502], running=True)
    print("BuildKit retry recovery, exhaustion, opt-out and authentication checks passed")
