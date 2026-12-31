"""Check Compose parallel flags using a disposable API socket and offline build previews."""
import argparse
import json
import os
from pathlib import Path
import socketserver
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlsplit


IMAGES = ["alpine:3.22", "busybox:1.37"]
NO_PARALLEL_WARNING = "option '--no-parallel' is DEPRECATED and will be ignored."
WARNING = "option '--parallel' is DEPRECATED and will be ignored."


class Engine(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, data):
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlsplit(self.path)
        assert url.path == "/v1.52/wick/compose/v1", self.path
        images = parse_qs(url.query)["images"][0].split(",")
        assert sorted(images) == sorted(IMAGES), images
        self.reply(json.dumps(dict(containers=[], volumes=False, publish=False,
                                   export_path=None, writable=False,
                                   images=[dict(name=name, digest=None) for name in images])).encode())

    def do_POST(self):
        url = urlsplit(self.path)
        assert url.path == "/v1.52/images/create", self.path
        query = parse_qs(url.query)
        image = query["fromImage"][0] + ":" + query["tag"][0]
        state = self.server
        with state.condition:
            state.seen.append(image)
            state.active += 1
            state.peak = max(state.peak, state.active)
            state.condition.notify_all()
            # Hold the first response briefly to expose concurrent admission.
            if len(state.seen) == 1:
                state.condition.wait_for(lambda: len(state.seen) == 2, timeout=1)
            state.active -= 1
        self.reply(b'{"status":"Digest: sha256:' + b"a" * 64 + b'"}\n')


class Server(socketserver.ThreadingUnixStreamServer):
    condition = threading.Condition()


def exercise(binary, home):
    sock = home / "api.sock"
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    (home / "compose.yaml").write_text("services:\n" + "".join(
        f"  service{i}: {{image: {image}}}\n" for i, image in enumerate(IMAGES)))
    with Server(str(sock), Engine) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            for root_flags, environment, file_limit, flags, peak in (
                ((), None, None, (), 2),
                ((), "1", None, (), 1),
                ((), None, "1", (), 1),
                ((), "2", "1", (), 2),
                (("--parallel=2",), "invalid", "1", (), 2),
                (("--parallel=2", "--parallel", "1"), None, None, (), 1),
                (("--parallel=0",), None, None, (), 2),
                (("--parallel=-1",), None, None, (), 2),
                (("--parallel=4",), None, None, ("--no-parallel",), 2),
                (("--parallel=4",), None, None, ("--no-parallel=true",), 2),
                (("--parallel=4",), None, None, ("--no-parallel=false",), 2),
                (("--parallel=4",), None, None, ("--no-parallel=false", "--no-parallel"), 2),
                (("--parallel=4",), None, None, ("--parallel",), 2),
                (("--parallel=4",), None, None, ("--parallel=true",), 2),
                (("--parallel=4",), None, None, ("--parallel=false",), 2),
                (("--parallel=4",), None, None, ("--parallel=false", "--parallel"), 2),
                (("--parallel=1",), None, None, ("--parallel", "--no-parallel"), 1),
                (("--parallel=4",), None, None, ("--no-parallel", "--parallel"), 2),
                (("--parallel=4",), None, None, ("service0", "--parallel", "service1"), 1),
            ):
                server.seen = []
                server.active = server.peak = 0
                run_env = dict(env)
                if environment is not None:
                    run_env["COMPOSE_PARALLEL_LIMIT"] = environment
                dotenv = home / ".env"
                if file_limit is not None:
                    dotenv.write_text(f"COMPOSE_PARALLEL_LIMIT={file_limit}\n")
                else:
                    dotenv.unlink(missing_ok=True)
                result = subprocess.run([binary, "compose", *root_flags, "pull", *flags],
                                        cwd=home, env=run_env, timeout=15, capture_output=True, text=True)
                assert result.returncode == 0, result.stderr
                assert sorted(server.seen) == sorted(IMAGES), server.seen
                assert server.peak == peak, (root_flags, flags, server.peak)
                for flag, warning in (("--parallel", WARNING), ("--no-parallel", NO_PARALLEL_WARNING)):
                    expected = any(arg.split("=")[0] == flag for arg in flags)
                    assert result.stderr.count(warning) == expected, result.stderr
                    assert warning not in result.stdout, result.stdout
            server.seen = []
            for flag in ("--no-parallel=invalid", "--parallel=invalid"):
                result = subprocess.run([binary, "compose", "pull", flag],
                                        cwd=home, env=env, timeout=10, capture_output=True, text=True)
                assert result.returncode != 0, result
                assert WARNING not in result.stderr, result.stderr
                assert NO_PARALLEL_WARNING not in result.stderr, result.stderr
            invalid = subprocess.run([binary, "compose", "pull"], cwd=home,
                                     env=dict(env, COMPOSE_PARALLEL_LIMIT="invalid"),
                                     timeout=10, capture_output=True, text=True)
            assert invalid.returncode != 0, invalid
            result = subprocess.run([binary, "compose", "pull", "--parallel=false", "--dry-run"],
                                    cwd=home, env=env, timeout=10, capture_output=True, text=True)
            assert result.returncode == 0, result.stderr
            assert result.stderr.count(WARNING) == 1, result.stderr
            assert sorted(result.stdout.splitlines()) == sorted(f"Would pull {image}" for image in IMAGES)
            assert not server.seen, server.seen
            (home / "limits.env").write_text("COMPOSE_PARALLEL_LIMIT=1\n")
            server.active = server.peak = 0
            result = subprocess.run([binary, "compose", "--env-file", "limits.env", "pull"],
                                    cwd=home, env=env, timeout=15, capture_output=True, text=True)
            assert result.returncode == 0, result.stderr
            assert sorted(server.seen) == sorted(IMAGES), server.seen
            assert server.peak == 1, server.peak
            assert not (home / ".wick").exists()
        finally:
            server.shutdown()
            worker.join()


def exercise_build(binary, home):
    (home / "compose.yaml").write_text("services:\n  app: {build: .}\n  extra: {build: .}\n")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/missing.sock")

    def invoke(*args, environment=env):
        return subprocess.run([binary, "compose", *args], cwd=home, env=environment,
                              timeout=10, capture_output=True, text=True)

    for root, tail in (((), ("--print",)), (("--dry-run",), ())):
        # A temporary project directory can end in an underscore. Compose
        # previews still show the derived name before real image validation.
        preview = invoke("-p", "tmp_", *root, "build", *tail)
        assert preview.returncode == 0 and "app" in preview.stdout, preview
        baseline = invoke(*root, "--parallel=1", "build", *tail)
        assert baseline.returncode == 0, baseline.stderr
        assert "app" in baseline.stdout and "extra" in baseline.stdout, baseline.stdout
        for flags in (("--parallel",), ("--parallel=true",), ("--parallel=false",),
                      ("--parallel=false", "--parallel")):
            result = invoke(*root, "--parallel=1", "build", *flags, *tail)
            assert result.returncode == 0, result.stderr
            assert result.stdout == baseline.stdout, result.stdout
            assert result.stderr == baseline.stderr, result.stderr
        assert invoke(*root, "build", "--parallel=invalid", *tail).returncode != 0
        assert invoke(*root, "build", *tail,
                      environment=dict(env, COMPOSE_PARALLEL_LIMIT="invalid")).returncode != 0
        assert invoke(*root, "--parallel=1", "build", *tail,
                      environment=dict(env, COMPOSE_PARALLEL_LIMIT="invalid")).returncode == 0
    assert not (home / ".wick").exists()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--build-only", action="store_true")
    args = parser.parse_args()
    binary = args.binary.resolve()
    if not args.build_only:
        with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
            exercise(binary, Path(directory))
        print("Compose root and legacy parallel flags passed pull scheduling")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise_build(binary, Path(directory))
    print("Compose root and legacy parallel flags passed build previews")
