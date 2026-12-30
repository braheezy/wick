"""Docker Engine v1.52 ContainerLogs, exercised in the disposable CLI VMs."""
import re
import select
import subprocess
import time


def run(cli, env, streams):
    def logs(*args):
        p = subprocess.run(["docker", "logs", *args, "journal"], env=env,
                           capture_output=True, timeout=6, check=True)
        return p.stdout, p.stderr

    def expect(expected, *args):
        result = logs(*args)
        if result != expected:
            raise RuntimeError((args, tuple((len(b), b[:100]) for b in result)))

    script = ("printf 'first\\nlong-line-split-'; sleep 0.1; printf 'across-packets\\n'; "
              "until test -e /tmp/go; do sleep 0.02; done; "
              "echo diagnostic >&2; sleep 0.1; printf 'end\\000partial'")
    cli("run", "-d", "--name", "journal", "alpine", "sh", "-ec", script)
    line = b"long-line-split-across-packets\n"
    for _ in range(60):
        if logs() == (b"first\n" + line, b""):
            break
        time.sleep(0.02)
    expect((line, b""), "--tail", "1")
    expect((b"", b""), "--tail", "0")
    expect((b"first\n" + line, b""), "--since", "1m", "--details")
    expect((b"", b""), "--until", "1m")
    timed, err = logs("-t")
    if err or not re.fullmatch((rb"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{9}Z " + rb"[^\n]+\n") * 2, timed):
        raise RuntimeError(("timestamps", timed, err))
    # With no writes, the event loop still has to retire this follower.
    expect((b"", b""), "--follow", "--tail", "0", "--until", str(int(time.time()) + 2))
    boundary = str(time.time())
    with subprocess.Popen(["docker", "logs", "-f", "--tail", "1", "journal"],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env) as child:
        try:
            if not select.select([child.stdout], [], [], 5)[0] or child.stdout.readline() != line:
                raise RuntimeError("missing replay")
            cli("exec", "journal", "touch", "/tmp/go")
            result = child.communicate(timeout=6)
            if child.returncode or result != (b"end\x00partial", b"diagnostic\n"):
                raise RuntimeError(("log follow", child.returncode, result))
        finally:
            child.kill()
    expect((b"end\x00partial", b"diagnostic\n"), "--details", "--since", boundary)
    expect((b"end\x00partial", b"diagnostic\n"), "--since", boundary)
    expect((b"first\n" + line, b""), "--until", boundary)
    expect((b"end\x00partial", b""), "--tail", "1", "-f")
    cli("rm", "journal")
    if streams:
        followers(cli, env)
        cli("run", "-d", "--name", "journal", "alpine", "sh", "-ec",
            "echo boot; exec sleep 60")
        with subprocess.Popen(["docker", "logs", "-f", "journal"], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                for generation in range(2):
                    if generation:
                        cli("restart", "-t", "0", "journal")
                    if not select.select([child.stdout], [], [], 5)[0] or child.stdout.readline() != b"boot\n":
                        raise RuntimeError(("restart stream", generation))
                cli("rm", "-f", "journal")
                if child.communicate(timeout=5) != (b"", b"") or child.returncode:
                    raise RuntimeError("follower did not retire after forced removal")
            finally:
                child.kill()
        cli("run", "-d", "--name", "journal", "alpine", "sh", "-ec",
            "yes '' | head -n 65536")
        cli("wait", "journal")
        full, diagnostic = logs("-t")
        if len(full) != 65536 * 32 or full.count(b"\n") != 65536 or diagnostic:
            raise RuntimeError(("timestamp replay truncated", len(full), diagnostic[:80]))
        cli("rm", "journal")
        print("Verified restart, forced removal and 65,536 timestamped lines", flush=True)
        cli("run", "-d", "--name", "journal", "alpine", "sh", "-ec",
            "head -c 262144 /dev/zero; printf '\\nlast\\n'")
        cli("wait", "journal")
        expect((b"last\n", b""), "--tail", "1")
        expect((bytes(65530) + b"\nlast\n", b""))
        cli("rm", "journal")
        cli("run", "-dt", "--name", "journal", "alpine", "sh", "-ec", "echo out; echo err >&2")
        cli("wait", "journal")
        expect((b"err\r\n", b""), "--tail", "1")
        cli("rm", "journal")
    print("Verified Docker logs replay, time windows, follow, binary data and stream selection", flush=True)


def followers(cli, env):
    import http.client
    import socket
    from contextlib import ExitStack

    def watch(stack, streams, expected=200):
        sock = stack.enter_context(socket.socket(socket.AF_UNIX))
        sock.settimeout(6)
        sock.connect(env["DOCKER_HOST"].removeprefix("unix://"))
        route = "/v1.52/containers/journal/logs?follow=1&tail=0&" + streams
        sock.sendall(f"GET {route} HTTP/1.1\r\nHost: wick\r\n\r\n".encode())
        response = stack.enter_context(http.client.HTTPResponse(sock))
        response.begin()
        if response.status != expected:
            raise RuntimeError(("follow status", response.status, expected))
        return response

    script = ("echo started; until test -e /tmp/go; do sleep 0.02; done; "
              "head -c 4194304 /dev/zero; echo done >&2")
    cli("run", "-d", "--name", "journal", "alpine", "sh", "-ec", script)
    with ExitStack() as stack:
        # Leave three readers stalled, repeatedly replace the fourth.
        for _ in range(3):
            watch(stack, "stdout=1")
        for _ in range(6):
            with ExitStack() as transient:
                watch(transient, "stderr=1")
        errors = watch(stack, "stderr=1")
        watch(stack, "stderr=1", 409)
        cli("exec", "journal", "touch", "/tmp/go")
        if errors.read() != b"\x02\x00\x00\x00\x00\x00\x00\x05done\n":
            raise RuntimeError("stderr crossed or blocked behind stalled followers")
        if cli("wait", "journal") != b"0\n":
            raise RuntimeError("stalled followers changed exit status")
    cli("rm", "journal")
    print("Verified follower limits, cancelled readers and 4 MiB under backpressure", flush=True)
