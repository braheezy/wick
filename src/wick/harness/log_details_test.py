"""Check native Wick logs flags and the Engine API query on a disposable socket."""
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
from urllib.parse import parse_qs, urlsplit

from progress_test import log_frame


def exercise(binary, root, listener):
    env = dict(HOME=str(root), DOCKER_HOST=f"unix://{root}/sock")
    cases = [
        ([], False),
        (["--details"], True),
        (["--details=true"], True),
        (["--details=false"], False),
        (["--details", "--details=false"], False),
        (["--details=false", "--details"], True),
        (["--details", "--details"], True),
    ]
    stdout, stderr = b"out\x00\n", b"diagnostic\n"
    for command in (["container", "logs"], ["logs"]):
        for flags, enabled in cases:
            args = [binary, *command, "--tail", "2", "-f", "-t", "journal", *flags]
            with subprocess.Popen(args, env=env, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as child:
                try:
                    with listener.accept()[0] as conn:
                        conn.settimeout(5)
                        request = b""
                        while b"\r\n\r\n" not in request:
                            packet = conn.recv(4096)
                            assert packet and len(request) < 8192
                            request += packet
                        method, route, _ = request.splitlines()[0].decode().split()
                        parsed = urlsplit(route)
                        assert method == "GET" and parsed.path.endswith("/containers/journal/logs")
                        query = dict(stdout=["1"], stderr=["1"], tail=["2"],
                                     follow=["1"], timestamps=["1"])
                        if enabled:
                            query["details"] = ["1"]
                        assert parse_qs(parsed.query) == query, route
                        conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n"
                                     b"Content-Type: application/vnd.docker.multiplexed-stream\r\n\r\n"
                                     + log_frame(1, stdout) + log_frame(2, stderr))
                    assert child.communicate(timeout=5) == (stdout, stderr)
                    assert child.returncode == 0
                finally:
                    if child.poll() is None:
                        child.kill()
        result = subprocess.run([binary, *command, "--details=invalid", "journal"],
                                env=env, capture_output=True, timeout=5)
        assert result.returncode != 0 and not result.stdout, result


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        root = Path(directory)
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(root / "sock"))
            listener.listen()
            listener.settimeout(5)
            exercise(Path(sys.argv[1]).resolve(), root, listener)
    print("Verified logs details query, aliases, explicit false, and stream bytes")
