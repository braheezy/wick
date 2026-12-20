"""Exercise installed command routing without a VM, registry, or user config."""
import json
import os
import pty
from pathlib import Path
import subprocess
import sys
import tempfile

BAKE = """
variable "TAG" { default = "dev" }
group "default" { targets = ["web", "deps"] }
target "base" {
  context = "."
  args = { TAG = "${TAG}" }
  secret = ["id=phase_service_token,env=PHASE_SERVICE_TOKEN"]
  cache-from = ["type=registry,ref=example.org/cache"]
  cache-to = ["type=registry,ref=example.org/cache,mode=max"]
}
target "web" {
  inherits = ["base"]
  tags = ["example.org/app:${TAG}"]
}
target "deps" {
  name = "deps-${arch}"
  matrix = { arch = ["amd64", "arm64"] }
  platforms = ["linux/${arch}"]
  output = ["type=cacheonly"]
}
"""

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], TAG="ci", TERM="xterm")

    def run(*args):
        return subprocess.check_output([wick, *args], cwd=home, env=env, text=True)

    assert "Common commands" in run()
    for path in ("compose", "compose up", "buildx bake", "run", "engine config"):
        page = run("help", *path.split())
        assert page == run(*path.split(), "--help")
        assert "wick " + path in page and "\033" not in page
    for extra, colored in (({}, True), ({"NO_COLOR": "1"}, False), ({"TERM": "dumb"}, False)):
        master, slave = pty.openpty()
        try:
            subprocess.run([wick, "compose", "up", "--help"], env=env | extra, stdout=slave, check=True, timeout=5)
            page = os.read(master, 4096)
            assert (b"\033[1;38;5;141m" in page) == colored
        finally:
            os.close(slave)
            os.close(master)
    assert "Usage" in run("help", "network", "inspect")
    assert run("context", "show").strip() == "default"
    assert "buildx" in run("buildx", "version")
    Path(home, "docker-bake.hcl").write_text(BAKE)
    targets = json.loads(run("buildx", "bake", "-f", "docker-bake.hcl",
                             "--set", "web.platform=linux/arm64", "--print"))["target"]
    assert targets["web"]["tags"] == ["example.org/app:ci"]
    assert targets["web"]["args"]["TAG"] == "ci"
    assert targets["web"]["platforms"] == ["linux/arm64"]
    assert targets["web"]["secret"][0]["env"] == "PHASE_SERVICE_TOKEN"
    for arch in ("amd64", "arm64"):
        assert targets["deps-" + arch]["platforms"] == ["linux/" + arch]
    assert not Path(home, ".wick").exists()
