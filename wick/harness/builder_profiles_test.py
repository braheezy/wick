"""Buildx v0.39.1 managed profiles with a disposable engine and cache."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    root = Path(tmp)
    # Provisioning and builds must both work without external command-line tools.
    env = dict(PATH=tmp, HOME=tmp)

    def run(*args, fail=False, **extra):
        p = subprocess.run([binary, *args], cwd=tmp, env=dict(env, **extra),
                           capture_output=True, text=True, timeout=120)
        if (p.returncode == 0) == fail:
            raise RuntimeError((args, p.returncode, p.stdout, p.stderr))
        return p.stdout

    def inspect(name, **extra):
        report = run("buildx", "inspect", "--bootstrap", **extra)
        assert report.splitlines()[0].split()[-1] == name, report
        assert "remote" in report and "linux/arm64" in report, report
        assert str(root / ".wick/buildkit.sock") in report, report

    run("buildx", "create", "--name=../escape", fail=True)
    assert not (root / ".wick").exists()
    try:
        run("buildx", "create", "ci", "--use", "--driver", "docker-container")
        inspect("ci")
        run("buildx", "create", "--name", "ci", fail=True)
        run("buildx", "create", "--name=other", "--bootstrap")
        inspect("ci")
        assert "other" in run("buildx", "ls")
        run("engine", "restart")
        inspect("ci")
        run("buildx", "use", "other")
        inspect("other")
        inspect("ci", BUILDX_BUILDER="ci")
        inspect("other", DOCKER_HOST=run("engine", "socket").strip())
        for directory in (root, root / ".gitlab/ci-image"):
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "Dockerfile").write_text("FROM scratch\nCOPY marker /marker\n")
            (directory / "marker").write_text("wick")
        run("buildx", "build", ".")
        run("buildx", "build", ".gitlab/ci-image")
        run("buildx", "build", "--load", "-t", "profile:local", "--metadata-file", "meta.json", ".")
        assert json.loads((root / "meta.json").read_text())["buildx.build.ref"].startswith("other/")
        run("image", "inspect", "profile:local")
        run("buildx", "build", "--load", "--platform", "linux/arm64", "--builder", "ci",
            "-t", "profile:ci", ".gitlab/ci-image")
        run("image", "inspect", "profile:ci")
        (root / "docker-bake.hcl").write_text('target "web" { tags = ["profile:web"] }')
        run("buildx", "bake", "--load", "--builder", "ci", "--metadata-file", "meta.json", "web")
        assert json.loads((root / "meta.json").read_text())["web"]["buildx.build.ref"].startswith("ci/")
        run("image", "inspect", "profile:web")
        # Context aliases must work with a different profile selected and leave it intact.
        run("context", "create", "local", "--docker", "host=" + run("engine", "socket").strip())
        run("context", "create", "remote", "--docker", "host=tcp://remote.invalid:2376")
        run("buildx", "bake", "--builder", "remote", "web", fail=True)
        for name in ("default", "local"):
            run("context", "use", name)
            current = run("context", "show").strip()
            assert current == name
            tag = "profile:" + name
            run("buildx", "bake", "--builder", current, "--set", "web.platform=linux/arm64",
                "--set", "web.tags=" + tag, "web")
            run("image", "inspect", tag)
            inspect("other")
        run("buildx", "create", "local")
        run("buildx", "bake", "--builder", "local", "--metadata-file", "meta.json", "web")
        assert json.loads((root / "meta.json").read_text())["web"]["buildx.build.ref"].startswith("local/")
        run("buildx", "rm", "local")
        context = root / "transfer"
        context.mkdir()
        (context / "Dockerfile").write_text("FROM scratch\nCOPY . /\n")
        (context / ".dockerignore").write_text("**/*.pem\nignored\n!ignored/keep\n")
        (context / "ignored").mkdir()
        (context / "ignored/drop").write_bytes(b"exclude")
        (context / "ignored/keep").write_bytes(b"keep")
        (context / "key.pem").write_bytes(b"exclude")
        # Cross the initial HTTP/2 window and gRPC message size in both directions.
        payload = bytes(range(256)) * 17001
        (context / "payload").write_bytes(payload)
        run("buildx", "build", "--cache-to", "type=local,dest=cache",
            "--output", "type=local,dest=export", "transfer")
        assert (root / "export/payload").read_bytes() == payload
        assert (root / "export/ignored/keep").read_bytes() == b"keep"
        assert not (root / "export/ignored/drop").exists()
        assert not (root / "export/key.pem").exists()
        assert json.loads((root / "cache/index.json").read_bytes())["manifests"]
        run("buildx", "build", "--cache-from", "type=local,src=cache", "transfer")
        run("buildx", "rm", "other")
        inspect("wick-native")
        run("buildx", "build", ".")
        run("buildx", "build", "-t", "profile:native", ".")
        run("image", "inspect", "profile:native")
        run("buildx", "rm", "wick-native", fail=True)
        run("buildx", "rm", "ci")
        run("buildx", "inspect", "ci", fail=True)
        assert not (root / ".docker/buildx/instances/ci").exists()
    finally:
        run("engine", "stop")
