"""Compare resolved local plans to Buildx v0.39.1 without starting an engine."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
reference = shutil.which("docker-buildx")
assert reference, "install docker-buildx for the differential test"
source = """
variable "TAG" { default = "v1" }
group "ci-arm64" { targets = ["web-arm64", "checks"] }
group "default" { targets = ["ci-php"] }
group "ci-php" { targets = ["checks"] }
target "base" {
  context = "."
  cache-from = ["type=registry,ref=example.org/cache"]
  secret = ["id=token,env=SERVICE_TOKEN"]
  args = { TAG = TAG, BASE = "a" }
  labels = { a = "x" }
  tags = ["repo/base"]
}
target "web" {
  inherits = ["base"]
  name = "web-${arch}"
  matrix = { arch = ["arm64", "amd64"] }
  platforms = ["linux/${arch}"]
  args = { FOO = arch }
  tags = ["repo/web:${arch}-${TAG}"]
}
target "checks" {
  inherits = ["base"]
  contexts = { src = "target:helper" }
  output = ["type=cacheonly"]
}
target "helper" {
  tags = ["repo/helper"]
  output = ["type=registry"]
}
"""
with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    (root / "docker-bake.hcl").write_text(source)
    env = dict(HOME=home, PATH=home, TAG="ci")

    def plan(cli, args, command="bake"):
        raw = subprocess.check_output([*cli, command, "--print", *args],
                                      cwd=home, env=env, timeout=10)
        return json.loads(raw)

    cases = [
        [],
        ["--file=docker-bake.hcl", "ci-php"],
        ["--set", "web-arm64.output=type=registry", "ci-arm64"],
        ["--set", "base.args.TAG=override", "web-amd64"],
        ["--set", "web-arm64.platform=linux/arm64", "web"],
        ["--load", "ci-arm64"],
        ["--push", "ci-arm64"],
        ["ci-php", "helper"],
        ["--sbom=true", "--provenance=false", "web"],
        ["--sbom=generator=fixture/scanner", "--provenance=mode=max", "web"],
    ]
    for args in cases:
        expected = plan([reference], args)
        actual = plan([wick, "buildx"], args)
        assert actual == expected, (args, actual, expected)
        aliased = plan([wick, "buildx"], args, command="f")
        assert aliased == plan([reference], args, command="f"), (args, aliased)
    assert not (root / ".wick").exists()
    print(f"Matched {len(cases)} Buildx Bake plans")
