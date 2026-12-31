"""Build both Linux architectures offline and load only native service images."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(client, archive, home):
    context = home / "app"
    context.mkdir()
    state = home / ".wick"
    state.mkdir(mode=0o700)
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args):
        result = subprocess.run([client, *args], env=env, cwd=context, text=True,
                                capture_output=True, timeout=120)
        if result.returncode:
            raise RuntimeError((args, result.stderr))
        return result

    (context / "check.go").write_text('''package main
import ("os"; "runtime"; "fmt")
func main() {
    if runtime.GOARCH != os.Getenv("TARGETARCH") { panic("unexpected architecture") }
    fmt.Println("verified-" + runtime.GOARCH)
}
''')
    for arch in ("arm64", "amd64"):
        subprocess.run(["go", "build", "-o", "check-" + arch, "check.go"], cwd=context,
                       env=dict(os.environ, GOOS="linux", GOARCH=arch, CGO_ENABLED="0", GOPROXY="off"),
                       check=True, timeout=120)
    (context / "Basefile").write_text('FROM scratch\nARG TARGETARCH\nCOPY check-$TARGETARCH /check\n')
    (context / "Dockerfile").write_text('FROM foundation\nARG TARGETARCH\nRUN ["/check"]\nCMD ["/check"]\n')
    (context / "compose.yaml").write_text("""name: platforms
services:
  base:
    image: wick-foundation:dev
    build:
      context: .
      dockerfile: Basefile
  app:
    image: wick-platforms:dev
    platform: linux/arm64
    build:
      context: .
      additional_contexts: {foundation: service:base}
      platforms: [linux/amd64, linux/arm64]
""")
    run("engine", "provision", state / "cache.ext4", "--archive", archive, "--gib", "1")
    try:
        result = run("compose", "build", "--no-cache", "app")
        for arch in ("amd64", "arm64"):
            assert "verified-" + arch in result.stderr, result.stderr
        base = json.loads(run("image", "inspect", "wick-foundation:dev").stdout)[0]
        assert base["Architecture"] == "arm64", base
        run("compose", "up", "--build", "--no-start", "app")
        image = json.loads(run("image", "inspect", "wick-platforms:dev").stdout)[0]
        assert image["Architecture"] == "arm64", image
    finally:
        run("engine", "stop")
    print("Verified linked multi-platform Compose RUN, native base and startup export")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(directory))
