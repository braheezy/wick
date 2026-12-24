"""Build with an independent Buildx builder and load into a disposable Wick pool."""
import argparse
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile


def run(path, builder, root, registry):
    def cli(*args):
        return subprocess.check_output(
            ["docker", "-H", "unix://" + path, *args], cwd=root, timeout=90)

    def api(route):
        with socket.socket(socket.AF_UNIX) as peer:
            peer.settimeout(5)
            peer.connect(path)
            peer.sendall(f"GET {route} HTTP/1.1\r\nHost: wick\r\n\r\n".encode())
            with http.client.HTTPResponse(peer) as reply:
                reply.begin()
                data = reply.read()
                assert reply.status == 200, (reply.status, data)
                return json.loads(data)

    api("/wick/compose/v1")
    info = cli("buildx", "inspect", builder).decode()
    if "BuildKit version: v0.26.2" not in " ".join(info.split()):
        raise RuntimeError("expected a running, independent BuildKit v0.26.2 builder")
    repo = "wick-probe/build-" + secrets.token_hex(4)
    first, second, latest = [repo + ":" + tag for tag in ("one", "two", "latest")]
    context = root / "context"
    context.mkdir()
    program = Path(__file__).resolve().parents[1] / "command_test.zig"
    subprocess.run(["zig", "build-exe", program, "-target", "aarch64-linux", "-O", "ReleaseSmall",
                    "-femit-bin=" + str(context / "app")], check=True, timeout=120)
    (context / "Dockerfile").write_text(
        'FROM scratch\nCOPY app /app\nCOPY payload /payload\nCOPY save /save\n'
        'ENTRYPOINT ["/app", "read-save"]\n')
    # Give overlapping exporters enough work to exercise socket backpressure.
    (context / "payload").write_bytes(os.urandom(4 * 1024 * 1024))
    (context / "save").write_bytes(b"before\n")
    (root / "docker-bake.hcl").write_text(f"""
group "default" {{
  targets = ["first", "second"]
}}
target "first" {{
  context = "./context"
  platforms = ["linux/arm64"]
  tags = ["{first}", "{latest}"]
}}
target "second" {{
  context = "./context"
  platforms = ["linux/arm64"]
  tags = ["{second}"]
  labels = {{ variant = "second" }}
}}
""")
    options = ["--builder", builder, "--load", "--metadata-file", "result.json",
               "--progress=plain"]

    def verify(tag, metadata, expected):
        image, = json.loads(cli("image", "inspect", tag))
        assert image["Id"] == metadata["containerimage.config.digest"]
        pinned = repo + "@" + metadata["containerimage.digest"]
        assert pinned in image["RepoDigests"], image
        for name in (tag, pinned):
            assert cli("run", "--rm", "--pull", "never", name) == expected
        return image

    cli("buildx", "build", *options, "--platform", "linux/arm64", "-t", latest, "./context")
    before = verify(latest, json.loads((root / "result.json").read_bytes()), b"before\n")
    (context / "save").write_bytes(b"after\n")
    for _ in range(2):
        cli("buildx", "bake", *options)
        results = json.loads((root / "result.json").read_bytes())
        one = verify(first, results["first"], b"after\n")
        two = verify(second, results["second"], b"after\n")
        assert before["Id"] != one["Id"] != two["Id"]
        assert sorted(one["RepoTags"]) == sorted([first, latest])
        rows = api("/system/df?verbose=1")["ImageUsage"]["Items"]
        ours = [row for row in rows if row["Id"] in (one["Id"], two["Id"])]
        assert len(ours) == 2 and all(row["SharedSize"] >= 4 * 1024 * 1024 for row in ours)
    if registry:
        (context / "Dockerfile").write_text(
            "FROM alpine@sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a\n"
            'COPY save /save\nRUN cp /save /built\nENTRYPOINT ["/bin/cat", "/built"]\n')
        tag = repo + ":registry"
        cli("buildx", "build", *options, "--platform", "linux/arm64", "-t", tag, "./context")
        verify(tag, json.loads((root / "result.json").read_bytes()), b"after\n")
        print("verified pinned Alpine base and RUN")
    print(f"verified Buildx, repeated two-target Bake, aliases, shared layers and digests for {repo}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("builder")
    parser.add_argument("--registry", action="store_true", help="also build with pinned Alpine and RUN")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        run(args.socket, args.builder, Path(directory), args.registry)
