"""Publish scratch images in a test VM, export its registry and assemble an index on macOS."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tarfile
import threading

wick = Path(sys.argv[1]).resolve()
fixture = Path(__file__).resolve().parent / "registry"
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    root = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp, BUILDX_NO_DEFAULT_ATTESTATIONS="1")
    config = root / ".docker/config.json"
    config.parent.mkdir()

    def login(endpoint):
        token = base64.b64encode(b"fixture:temporary").decode()
        config.write_text(json.dumps({"auths": {endpoint: {"auth": token}}}))

    def ready(process, stream, marker):
        # Bound startup even if BuildKit never gets as far as the RUN step.
        timeout = threading.Timer(90, process.kill)
        timeout.start()
        try:
            for line in stream:
                if marker in line:
                    return line.strip()
                if "ERROR" in line:
                    print(line.rstrip())
            raise RuntimeError("registry did not start")
        finally:
            timeout.cancel()

    def invoke(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=root, env=env,
                                capture_output=True, text=True, timeout=120)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.stdout, result.stderr))
        return result.stdout

    def run(*args, **kwargs):
        return invoke("buildx", *args, **kwargs)

    def statement(data):
        try:
            value = json.loads(data)
        except (UnicodeDecodeError, ValueError):
            return False
        return isinstance(value, dict) and value.get("predicateType") == "https://spdx.dev/Document"

    def assert_sbom(archive):
        with tarfile.open(archive) as exported:
            assert any(statement(exported.extractfile(member).read())
                       for member in exported.getmembers()
                       if member.isfile() and member.name.startswith("blobs/sha256/")
                       and member.size < 4 << 20), archive

    context = root / "server"
    context.mkdir()
    for system, target in (("linux", context), ("darwin", root)):
        subprocess.run(["go", "build", "-mod=readonly", "-o", target / "registry", "."],
                       cwd=fixture, check=True, timeout=120,
                       env=dict(os.environ, GOOS=system, GOARCH="arm64", CGO_ENABLED="0"))
    (context / "Dockerfile").write_text("""FROM scratch AS registry
COPY registry /registry
RUN ["/registry"]
FROM scratch
COPY --from=registry /store /
""")
    image = root / ".gitlab/ci-image"
    image.mkdir(parents=True)
    (image / "Dockerfile").write_text("FROM scratch\nCOPY marker /marker\n")
    (root / "Dockerfile.amd64").write_text("""FROM alpine:3.22 AS check
RUN uname -m > /machine && grep -qx x86_64 /machine
FROM scratch
COPY --from=check /machine /machine
""")
    (root / "marker").write_text("fixture")
    (root / ".dockerignore").write_text("*\n!marker\n")
    guest = "127.0.0.1:5019"
    repo = guest + "/test/image"
    (root / "docker-bake.hcl").write_text("""
group "ci-arm64" { targets = ["checks", "web-arm64"] }
group "ci-amd64" { targets = ["checks", "web-amd64"] }
group "ci-php" { targets = ["checks"] }
target "web" {
  context = "."
  dockerfile = ".gitlab/ci-image/Dockerfile"
}
target "release" {
  inherits = ["web"]
  name = "web-${arch}"
  matrix = { arch = ["arm64", "amd64"] }
  platforms = ["linux/${arch}"]
  tags = ["REPO:bake"]
  output = ["type=cacheonly"]
}
target "source" {
  inherits = ["web"]
  tags = ["127.0.0.1:1/unreachable:must-not-push"]
  output = ["type=registry"]
}
target "checks" {
  dockerfile-inline = "FROM scratch\\nCOPY --from=source /marker /checked\\n"
  contexts = { source = "target:source" }
  output = [{ dest = "checked", type = "local" }]
}
""".replace("REPO", repo))
    login(guest)
    try:
        run("create", "ci", "--use", "--bootstrap")
        server = subprocess.Popen([wick, "buildx", "build", "--progress=plain", "--no-cache",
                                   "--output=type=local,dest=store", "server"],
                                  cwd=root, env=env, stderr=subprocess.PIPE, text=True)
        try:
            ready(server, server.stderr, guest)
            cache = "type=registry,ref=" + repo + ":cache"
            run("build", "--platform", "linux/arm64", "-f", ".gitlab/ci-image/Dockerfile",
                "--cache-to", cache + ",mode=max", ".")
            for arch in ("arm64", "amd64"):
                recipe = "Dockerfile.amd64" if arch == "amd64" else ".gitlab/ci-image/Dockerfile"
                run("build", "--platform", "linux/" + arch, "-f", recipe,
                    "--cache-from", cache, "-t", repo + ":" + arch, "--push", ".")
            run("build", "--platform", "linux/amd64,linux/arm64", "-f",
                ".gitlab/ci-image/Dockerfile", ".")
            current = subprocess.check_output([wick, "context", "show"], cwd=root,
                                              env=env, text=True).strip()
            run("bake", "--builder", current, "--set", "web.platform=linux/arm64", "web")
            run("bake", "-f", "docker-bake.hcl", "ci-php")
            assert (root / "checked/checked").read_text() == "fixture"
            (root / "Dockerfile.compose").write_text("FROM scratch\nCOPY --from=base /marker /marker\n")
            (root / "compose.yaml").write_text(f"""name: push-fixture
services:
  app:
    image: {repo}:compose
    build:
      context: .
      dockerfile: Dockerfile.compose
      tags: [{repo}:compose-extra]
      additional_contexts: {{base: 'service:base'}}
  base:
    build:
      context: .
      dockerfile: .gitlab/ci-image/Dockerfile
      tags: [test/no-push:base]
""")

            def cli(*args):
                result = subprocess.run([wick, *args], cwd=root, env=env,
                                        capture_output=True, text=True, timeout=120)
                assert result.returncode == 0, result
                return result.stdout

            private_project = (root / "compose.yaml").read_text()
            (root / "compose.yaml").write_text(private_project.replace(repo, "test/compose"))
            cli("compose", "build", "--push", "--push=false", "app")
            cli("image", "inspect", "test/compose:compose")
            cli("image", "inspect", "test/compose:compose-extra")
            (root / "compose.yaml").write_text(private_project)
            cli("compose", "build", "--push", "app")
            cli("image", "inspect", "push-fixture-base")
            cli("image", "inspect", "test/no-push:base")
            assert not cli("ps", "-aq").strip()

            # OCI export must contain an SPDX statement generated by BuildKit.
            archive = root / "sbom.tar"
            run("b", "--sbom=true", "--provenance=false",
                f"--output=type=oci,dest={archive}", "-f", ".gitlab/ci-image/Dockerfile", ".")
            assert_sbom(archive)
            archive.unlink()
            run("build", "--attest=type=sbom", "--provenance=false",
                f"--output=type=oci,dest={archive}", "-f", ".gitlab/ci-image/Dockerfile", ".")
            assert_sbom(archive)
            (root / "attest.hcl").write_text(f'''target "default" {{
  context = "."
  dockerfile = ".gitlab/ci-image/Dockerfile"
  output = ["type=oci,dest={archive}"]
  attest = ["type=sbom,disabled=true"]
}}''')
            archive.unlink()
            run("bake", "-f", "attest.hcl", "--sbom=true", "--provenance=false")
            assert_sbom(archive)
            archive.unlink()
            run("f", "-f", "attest.hcl", "--sbom=true", "--provenance=false")
            assert_sbom(archive)
            # The same scanner runs from a Compose build without loading an
            # attestation index into the classic image store.
            (root / "compose.yaml").write_text(f"""services:
  app:
    image: {repo}:attested
    build:
      context: .
      dockerfile: .gitlab/ci-image/Dockerfile
      sbom: false
""")
            invoke("compose", "build", "--push", "--sbom=true", "--provenance=false", "app")
            # Disabled attestations remain compatible with classic local loads.
            for command in (("build",), ("image", "build"), ("builder", "build")):
                archive.unlink()
                invoke(*command, "--sbom=true", "--provenance=false",
                       f"--output=type=oci,dest={archive}", "-f", ".gitlab/ci-image/Dockerfile", ".")
                assert_sbom(archive)
                invoke(*command, "--sbom=false", "--provenance=false", "-t", "test/local:disabled",
                       "-f", ".gitlab/ci-image/Dockerfile", ".")
                invoke("image", "inspect", "test/local:disabled")
            run("bake", "-f", "docker-bake.hcl", "ci-amd64")
            run("bake", "-f", "docker-bake.hcl", "--set", "web-arm64.output=type=registry", "ci-arm64")
            _, errors = server.communicate(timeout=30)
            assert server.returncode == 0, errors
        finally:
            if server.poll() is None:
                server.kill()
                server.wait()
    finally:
        subprocess.run([wick, "engine", "stop"], env=env, check=True, timeout=45)

    # The registry captures the pushed index and stores its statement blobs.
    attested = json.loads((root / "store/attested").read_text())
    assert any(entry.get("annotations", {}).get("vnd.docker.reference.type") ==
               "attestation-manifest" for entry in attested["manifests"])
    assert any(statement(blob.read_bytes())
               for blob in (root / "store/sha256").iterdir() if blob.stat().st_size < 4 << 20)

    host = subprocess.Popen([root / "registry", root / "store"], stdout=subprocess.PIPE, text=True)
    try:
        endpoint = ready(host, host.stdout, "127.0.0.1:")
        assert endpoint.startswith("127.0.0.1:")
        repo = endpoint + "/test/image"
        run("imagetools", "inspect", repo + ":arm64", fail=True)
        login(endpoint)
        run("imagetools", "create", "-t", repo + ":copy", repo + ":arm64")
        run("imagetools", "create", "-t", repo + ":latest", "-t", repo + ":ci",
            "--annotation", "index:io.example.short_sha=123abc", repo + ":amd64", repo + ":arm64")

        def inspect(tag):
            return json.loads(run("imagetools", "inspect", "--raw", repo + ":" + tag))

        index = inspect("latest")
        assert index == inspect("ci")
        assert inspect("bake") == inspect("arm64")
        assert inspect("compose") == inspect("compose-extra")
        for entry in index["manifests"]:
            source = root / "store" / entry["platform"]["architecture"]
            assert entry["digest"] == "sha256:" + hashlib.sha256(source.read_bytes()).hexdigest()
        assert index["annotations"]["io.example.short_sha"] == "123abc"
        assert {m["platform"]["architecture"] for m in index["manifests"]} == {"amd64", "arm64"}
        assert inspect("copy")["manifests"][0]["platform"]["architecture"] == "arm64"
        assert "linux/arm64" in run("imagetools", "inspect", repo + ":latest")
    finally:
        host.terminate()
        host.wait()
