"""Inspect effective container working directories with Wick and stock Docker."""
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    root = Path(home)
    env = dict(HOME=home, PATH=os.environ["PATH"])
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, prefix=(wick,), fail=False, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, capture_output=True,
                                text=True, timeout=timeout)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    def fixtures():
        # Reuse a pulled ARM64 image's exact layers, creating one configured
        # WORKDIR and one absent WORKDIR independently of the registry tag.
        source = root / "alpine.tar"
        run("save", "-o", str(source), "alpine")
        with tarfile.open(source) as archive:
            record, = json.load(archive.extractfile("manifest.json"))
            image_config = json.load(archive.extractfile(record["Config"]))
            layers = [(name, archive.extractfile(name).read()) for name in record["Layers"]]
        tags = ("wick-workdir-fixture:local", "wick-empty-workdir-fixture:local")
        for index, (tag, directory) in enumerate(zip(tags, ("/tmp", ""))):
            target = root / f"workdir-{index}.tar"
            cfg = dict(image_config, config=dict(image_config["config"]))
            if directory:
                cfg["config"]["WorkingDir"] = directory
            else:
                cfg["config"].pop("WorkingDir", None)
            manifest = dict(record, Config="config.json", RepoTags=[tag])
            with tarfile.open(target, "w", format=tarfile.USTAR_FORMAT) as archive:
                for name, data in [("manifest.json", json.dumps([manifest]).encode()),
                                   ("config.json", json.dumps(cfg).encode()), *layers]:
                    item = tarfile.TarInfo(name)
                    item.size = len(data)
                    archive.addfile(item, io.BytesIO(data))
            run("load", "-i", str(target))
            actual = json.loads(run("image", "inspect", tag))[0]["Config"].get("WorkingDir", "")
            assert actual == directory
        return tags

    def inspect_dir(container, directory, clients):
        for client in clients:
            row = json.loads(run("inspect", container, prefix=client))[0]
            assert row["Config"]["WorkingDir"] == directory, row
            assert run("inspect", "-f", "{{.Config.WorkingDir}}", container, prefix=client) == directory

    try:
        run("pull", "alpine")
        image, empty_image = fixtures()
        docker = ("docker", "-H", run("engine", "socket"))
        clients = ((wick,), docker)
        alpine_default = json.loads(run("image", "inspect", "alpine"))[0]["Config"].get("WorkingDir", "")
        for client in clients:
            for source, flags, directory in (
                ("alpine", (), alpine_default),
                (empty_image, (), ""),
                ("alpine", ("-w", "/tmp"), "/tmp"),
                (image, (), "/tmp"),
                (image, ("--workdir=/etc",), "/etc"),
                (image, ("--workdir=/",), "/"),
            ):
                container = run("container", "create", *flags, source, "sleep", "300", prefix=client)
                inspect_dir(container, directory, clients)
                run("start", container, prefix=client)
                assert run("exec", container, "pwd", prefix=client) == (directory or "/")
                assert run("exec", "-w", "/usr", container, "pwd", prefix=client) == "/usr"
                inspect_dir(container, directory, clients)
                run("restart", "-t", "0", container, prefix=client)
                assert run("exec", container, "pwd", prefix=client) == (directory or "/")
                inspect_dir(container, directory, clients)
                run("stop", "-t", "0", container, prefix=client)
                inspect_dir(container, directory, clients)
                run("rm", container, prefix=client)

            for directory in ("relative", "/" + "a" * 256):
                run("create", "-w", directory, image, fail=True, prefix=client)
            assert not run("ps", "-aq")
            container = run("create", empty_image, prefix=client)
            inspect_dir(container, "", clients)
            run("rm", container, prefix=client)

        stack = ("compose", "-p", "inspect-directory")
        compose_file = root / "compose.yaml"

        def save(directory):
            compose_file.write_text(json.dumps({"services": {"app": {
                "image": image, "working_dir": directory, "command": ["sleep", "300"]
            }}}))

        save("/etc")
        run(*stack, "up", "-d")
        original = run(*stack, "ps", "-q", "app")
        inspect_dir(original, "/etc", clients)
        assert run(*stack, "exec", "-T", "app", "pwd") == "/etc"
        assert run(*stack, "exec", "-T", "-w", "/tmp", "app", "pwd") == "/tmp"
        assert run(*stack, "run", "--rm", "-T", "--no-deps",
                   "--workdir=/usr", "app", "pwd") == "/usr"
        inspect_dir(original, "/etc", clients)
        run(*stack, "up", "-d")
        assert run(*stack, "ps", "-q", "app") == original
        save("/usr")
        run(*stack, "up", "-d")
        replacement = run(*stack, "ps", "-q", "app")
        assert replacement != original
        inspect_dir(replacement, "/usr", clients)
        assert run(*stack, "exec", "-T", "app", "pwd") == "/usr"
        run(*stack, "down", "-t", "0")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified Config.WorkingDir, image inheritance, overrides, exec isolation, lifecycle and Compose replacement")
