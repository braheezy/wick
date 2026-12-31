"""Compose linked checks over disposable Engine and BuildKit v0.26.2 sockets."""
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from build_retry_test import frame, header
from compose_menu_test import reply_snapshot


# BuildKit v0.26.2 api/services/control/control.proto. Only length-delimited
# SolveRequest fields are sent by this fixture's client.
def fields(data):
    while data:
        key, length = data[:2]
        assert key & 7 == 2
        data = data[2:]
        if length >= 128:
            length = (length & 127) | data[0] << 7
            data = data[1:]
        assert len(data) >= length
        yield key >> 3, data[:length]
        data = data[length:]


def field(number, value):
    assert len(value) < 128
    return bytes([number << 3 | 2, len(value)]) + value


def receive(conn, stream):
    conn.settimeout(4)
    with conn.makefile("rb") as source:
        assert source.read(24).startswith(b"PRI * HTTP/2.0")
        for _ in range(32):
            head = source.read(9)
            assert len(head) == 9
            payload = source.read(int.from_bytes(head[:3], "big"))
            if head[3] == 0 and head[4] & 1 and head[8] == stream:
                return payload[5:]
    raise AssertionError("missing request")


def respond(conn, stream, body):
    ok = header(b"grpc-status", b"0")
    reply = frame(4, 0, 0, b"") + frame(1, 4, stream, b"\x88")
    reply += frame(0, 0, stream, b"\0" + len(body).to_bytes(4, "big") + body)
    reply += frame(1, 5, stream, ok)
    if stream == 3:
        reply += frame(1, 5, 5, b"\x88" + ok)
    conn.sendall(reply)


def check_target(listener, service, fail):
    with listener.accept()[0] as conn:
        entries = list(fields(receive(conn, 3)))
        solve = dict(entries)
        attrs = dict(tuple(v for _, v in fields(pair)) for n, pair in entries if n == 7)
        assert solve[6] == b"dockerfile.v0" and attrs[b"requestid"] == b"frontend.lint"
        assert 13 not in solve and not solve[8], solve
        assert attrs[b"label:com.docker.compose.service"] == service, attrs
        if service in (b"web", b"api"):
            assert attrs.get(b"label:flag") == b"" and attrs[b"label:team"] == b"new", attrs
            assert attrs.get(b"build-arg:EMPTY") == b"" and attrs[b"build-arg:MODE"] == b"final", attrs
            assert b"build-arg:UNSET" not in attrs and attrs.get(b"build-arg:CLEAR") == b"", attrs
            assert attrs[b"build-arg:EXPR"] == b"${HOME}" and attrs[b"build-arg:CLI"] == b"${ARG}", attrs
            assert attrs[b"add-hosts"] == b"mirror=192.0.2.20,mirror=192.0.2.10,mirror=::1", attrs
            assert attrs[b"context:foundation"] == b"docker-image://scratch", attrs
            assert attrs[b"context"] == b"https://example.invalid/app.tar.gz", attrs
            assert attrs[b"dockerfilekey"] == b"dockerfile" and attrs[b"filename"] == b"Dockerfile", attrs
        elif service == b"independent":
            assert attrs[b"context"] == b"https://example.invalid/repo.git#main:src", attrs
            assert attrs[b"filename"] == b"docker/App" and b"dockerfilekey" not in attrs, attrs
            assert attrs[b"context:assets"] == b"https://example.invalid/assets.tar.gz", attrs
            assert attrs[b"context:runtime"] == b"docker-image://alpine:3", attrs
        else:
            assert b"context" not in attrs and b"dockerfilekey" not in attrs, attrs
        respond(conn, 3, b"")
    with listener.accept()[0] as conn:
        assert receive(conn, 1) == field(2, solve[1]) + b"\x18\x01"
        metadata = {b"result.statuscode": b"1" if fail else b"0",
                    b"result.txt": b"FromAsCasing" if fail else b"", b"result.json": b"{}"}
        record = field(1, solve[1])
        for key, value in metadata.items():
            record += field(9, field(1, key) + field(2, value))
        respond(conn, 1, b"\x08\x01" + field(2, record))


def run(binary, root, fail):
    project = """name: check
services:
  web: &consumer
    build:
      context: https://example.invalid/app.tar.gz
      dockerfile_inline: FROM foundation
      labels: [flag, team=old, team=new]
      args: [EMPTY=, UNSET=default, MODE=stale, MODE=final, CLEAR=default, "EXPR=$${HOME}"]
      extra_hosts: {mirror: [192.0.2.20, 192.0.2.10, "::1"]}
      additional_contexts: {foundation: service:base}
  api: *consumer
  independent:
    build:
      context: https://example.invalid/repo.git#main:src
      dockerfile: docker/App
      additional_contexts:
        assets: https://example.invalid/assets.tar.gz
        runtime: docker-image://alpine:3
  base:
    build:
      dockerfile_inline: FROM scratch
      x-ci: {stage: ignored}
      additional_contexts: []
      no_cache_filter: []
      extra_hosts: {}
      cache_to: [type=inline]
"""
    (root / "compose.yaml").write_text(project)
    with socket.socket(socket.AF_UNIX) as engine, socket.socket(socket.AF_UNIX) as worker:
        for sock, name in [(engine, "engine"), (worker, "worker")]:
            sock.bind(str(root / name))
            sock.listen()
            sock.settimeout(5)
        env = dict(HOME=str(root), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{root}/engine",
                   BUILDKIT_HOST=f"unix://{root}/worker")
        args = [binary, "compose", "--parallel", "1", "build", "--check",
                "--build-arg", "UNSET", "--build-arg=CLEAR=", "--build-arg=CLI=${ARG}", "web", "api", "independent"]
        with subprocess.Popen(args, cwd=root, env=env, stderr=subprocess.PIPE, text=True) as proc:
            try:
                reply_snapshot(engine)
                for service in [b"base", b"web", b"api", b"independent"]:
                    check_target(worker, service, fail and service == b"base")
                _, err = proc.communicate(timeout=5)
                assert (proc.returncode != 0) == fail, err
                assert ("FromAsCasing" in err) == fail, err
                assert err.count("no warnings found") == 4 - int(fail), err
            except Exception:
                proc.kill()
                print(proc.communicate()[1])
                raise


if __name__ == "__main__":
    for failed in (False, True):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as temp:
            run(Path(sys.argv[1]).resolve(), Path(temp), failed)
    print("Linked BuildKit lint requests and shared dependency diagnostics passed")
