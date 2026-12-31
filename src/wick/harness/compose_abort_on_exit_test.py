"""Check exit and failure cascades against a disposable socket or signed Wick runtime."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import tempfile

from progress_test import log_frame, respond


FLAG = "--abort-on-container-exit"
FAILURE_FLAG = "--abort-on-container-failure"
IMAGE = "alpine:3.22"


def definition(code=0, restart="no", peer_code=None):
    peer = ["sleep", "300"]
    if peer_code is not None:
        peer = ["sh", "-ec", f"sleep 3; exit {peer_code}"]
    return f"""services:
  job:
    image: {IMAGE}
    restart: "{restart}"
    command: ["sh", "-ec", "echo job-exit; sleep 1; exit {code}"]
  peer:
    image: {IMAGE}
    depends_on: [job]
    command: {json.dumps(peer)}
    scale: 2
    stop_grace_period: 1s
  other:
    image: {IMAGE}
    command: ["sleep", "300"]
    stop_grace_period: 1s
"""


def die(identity, code):
    return (json.dumps(dict(Type="container", Action="die", Actor=dict(
        ID=identity, Attributes=dict(exitCode=str(code))))) + "\n").encode()


def stop_reply(listener, identity, status):
    with listener.accept()[0] as conn:
        conn.settimeout(3)
        data = b""
        while b"\r\n\r\n" not in data:
            packet = conn.recv(4096)
            assert packet and len(data) < 8192
            data += packet
        assert data.startswith(f"POST /v1.52/containers/{identity}/stop?t=".encode()), data
        conn.sendall(f"HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".encode())


def mock(binary, home, failure=False):
    (home / "compose.yaml").write_text(definition())
    env = dict(HOME=str(home), DOCKER_HOST=f"unix://{home}/sock", PATH=os.environ["PATH"])
    containers = []
    for i, (service, number) in enumerate((("job", 1), ("peer", 1), ("peer", 2), ("other", 1))):
        owner = dict(project="demo", service=service, number=number, hash="c" * 64)
        containers.append(dict(id="abcd"[i] * 64, name=f"demo-{service}-{number}", owner=owner,
                               state="running", digest="sha256:" + "e" * 64, private=False,
                               published=False, bound=False))
    snapshot = dict(capacity=32, containers=containers,
                    images=[dict(name=IMAGE, digest="sha256:" + "e" * 64)] * 2, volumes=False,
                    publish=False, export_path=None, writable=False)
    selected = [record["id"] for record in containers[:3]]
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        cases = ((0, ["job", "peer"]), (7, ["job", "peer"]), (7, ["peer"]))
        for code, targets in cases:
            job_selected = "job" in targets
            command = [binary, "compose", "-p", "demo", "--progress=plain", "up",
                       "--no-recreate", "--attach-dependencies", FAILURE_FLAG if failure else FLAG, *targets]
            with subprocess.Popen(command, env=env, cwd=home, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as proc, ExitStack() as connections:
                try:
                    with respond(listener, b"/wick/compose/v1?images=") as conn:
                        conn.sendall(json.dumps(snapshot).encode())
                    streams = {}
                    for identity in selected:
                        stream = connections.enter_context(respond(
                            listener, f"/containers/{identity}/logs?".encode()))
                        streams[identity] = stream
                        stream.sendall(log_frame(1, b"ready\n"))
                        if (code == 0 or failure) and identity == selected[0]:
                            stream.close()  # A short-lived job before event replay.
                    events = connections.enter_context(respond(listener, b"/events?"))
                    events.sendall(die(containers[3]["id"], 99))
                    if not job_selected:
                        events.sendall(die(selected[0], 99))
                    assert not select.select([listener], [], [], 0.15)[0]
                    if failure:
                        # A successful job cannot stop peers even after its logs end.
                        events.sendall(die(selected[0], 0))
                        assert not select.select([listener], [], [], 0.15)[0]
                        assert proc.poll() is None
                        if code == 0:
                            # All logs may close before the last successful die is received.
                            for identity in selected[1:]:
                                streams[identity].close()
                            events.sendall(die(selected[1], 0))
                            assert proc.poll() is None
                            events.sendall(die(selected[2], 0))
                            stdout, stderr = proc.communicate(timeout=5)
                            assert proc.returncode == 0, (stdout, stderr)
                            assert stdout.count(b"ready") == 3, stdout
                            assert not select.select([listener], [], [], 0.15)[0]
                            continue
                    # The other followers can remain open while the die arrives in chunks.
                    exited = selected[0] if job_selected and not failure else selected[1]
                    message = die(exited, code)
                    events.sendall(message[:20])
                    events.sendall(message[20:])
                    stopping = selected if job_selected else selected[1:]
                    for identity in reversed(stopping):
                        stopped = identity == exited or (failure and identity == selected[0])
                        stop_reply(listener, identity, "304 Not Modified" if stopped
                                   else "204 No Content")
                    stdout, stderr = proc.communicate(timeout=5)
                    assert proc.returncode == code, (stdout, stderr, proc.returncode)
                    assert stdout.count(b"ready") == 3, stdout
                except Exception:
                    if proc.poll() is None:
                        proc.kill()
                    stdout, stderr = proc.communicate(timeout=5)
                    print(stdout, stderr)
                    raise
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()


def named_status(binary, home):
    (home / "compose.yaml").write_text(definition())
    env = dict(HOME=str(home), DOCKER_HOST=f"unix://{home}/named.sock", PATH=os.environ["PATH"])
    records = [dict(id=letter * 64, name=f"demo-{service}-{number}",
                    owner=dict(project="demo", service=service, number=number, hash="c" * 64),
                    state="running", digest="sha256:" + "e" * 64, private=False,
                    published=False, bound=False)
               for letter, service, number in (("a", "job", 1), ("b", "peer", 1), ("c", "peer", 2))]
    job, peer, replica = [record["id"] for record in records]
    snapshot = dict(capacity=32, containers=records,
                    images=[dict(name=IMAGE, digest="sha256:" + "e" * 64)] * 2,
                    volumes=False, publish=False, export_path=None, writable=False)
    base = [binary, "compose", "-p", "demo", "--progress=plain", "up", "--no-recreate"]
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(home / "named.sock"))
        listener.settimeout(5)
        listener.listen()
        for args in (("--exit-code-from=missing",), ("--exit-code-from=job", "--detach"),
                     ("--exit-code-from=job", "--wait")):
            result = subprocess.run(base + list(args), env=env, cwd=home,
                                    capture_output=True, timeout=5)
            assert result.returncode != 0, result
            assert not select.select([listener], [], [], 0)[0]
        for source, trigger, source_code, extra in (
            ("job", job, 7, []),
            ("peer", job, 143, ["--attach", "job"]),
            ("peer", job, 0, [FAILURE_FLAG]),
        ):
            command = base + ["--exit-code-from", source, "job", "peer"] + extra
            with subprocess.Popen(command, env=env, cwd=home, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as proc, ExitStack() as connections:
                try:
                    with respond(listener, b"/wick/compose/v1?images=") as conn:
                        conn.sendall(json.dumps(snapshot).encode())
                    for identity in (job, peer, replica):
                        conn = connections.enter_context(respond(listener, f"/containers/{identity}/logs?".encode()))
                        conn.sendall(log_frame(1, b"ready\n"))
                    events = connections.enter_context(respond(listener, b"/events?"))
                    events.sendall(die(trigger, 7))
                    for identity in (replica, peer, job):
                        stop_reply(listener, identity, "304 Not Modified" if identity == trigger else "204 No Content")
                    if source == "peer":
                        events.sendall(die(replica, source_code) + die(peer, 99))
                    stdout, stderr = proc.communicate(timeout=5)
                    assert proc.returncode == source_code, (stdout, stderr, proc.returncode)
                    assert stdout.count(b"ready") == (1 if extra and extra[0] == "--attach" else 3), stdout
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()


def runtime(binary, home, failure=False, named=False):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])
    config = home / "compose.yaml"

    def run(*args, code=0):
        result = subprocess.run([binary, *args], cwd=home, env=env, text=True,
                                capture_output=True, timeout=90)
        assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout

    def stack(*args, **kwargs):
        return run("compose", "-p", "aborttrial", "--progress=plain", *args, **kwargs)

    def ids(*services):
        return set(stack("ps", "-a", "-q", *services).splitlines())

    config.write_text(definition())
    try:
        run("pull", IMAGE)
        stack("up", "-d", "other")
        unrelated = ids("other")
        assert len(unrelated) == 1
        original = None
        for code, restart in ((0, "no"), (0, "no"), (7, "always")):
            config.write_text(definition(peer_code=code) if failure else definition(code, restart))
            flag = ("--exit-code-from=job" if named else FAILURE_FLAG if failure else FLAG)
            output = stack("up", flag, "job", "peer", code=code)
            assert "job-exit" in output, output
            current = ids("job", "peer")
            assert len(current) == 3, current
            assert set(stack("ps", "-q").splitlines()) == unrelated
            if failure:
                states = [record["State"] for record in json.loads(run("inspect", *sorted(current)))]
                assert all(state["Status"] == "exited" for state in states), states
                assert code in {state["ExitCode"] for state in states}, states
                if code == 0:
                    assert all(state["ExitCode"] == 0 for state in states), states
            if original is None:
                original = current
            elif code == 0:
                assert current == original
            else:
                assert len(current & original) == (1 if failure else 2), current
        stack("down")
        assert not ids()
    finally:
        run("engine", "stop")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=Path)
    parser.add_argument("--runtime", action="store_true")
    parser.add_argument("--failure", action="store_true")
    parser.add_argument("--named", action="store_true", help="exercise named status on the runtime")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        if args.runtime:
            assert not (args.failure and args.named)
            runtime(args.wick.resolve(), Path(directory), args.failure, args.named)
        else:
            mock(args.wick.resolve(), Path(directory), args.failure)
        if not args.runtime and not args.failure:
            named_status(args.wick.resolve(), Path(directory))
    print(f"Compose {'--exit-code-from' if args.named else FAILURE_FLAG if args.failure else FLAG} passed")
