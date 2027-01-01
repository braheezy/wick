"""Round-trip tagged ARM64 images with both clients on a disposable engine."""
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

from image_fixture import seed

wick = Path(sys.argv[1]).resolve()
program = Path(sys.argv[2]).resolve()


def contents(data):
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        entries = tar.getmembers()
        assert len({entry.name for entry in entries}) == len(entries)
        return {entry.name: tar.extractfile(entry).read() for entry in entries}


def pack(files):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in files.items():
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
    return out.getvalue()


with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
    home = Path(directory)
    state = home / ".wick"
    store = state / "store"
    state.mkdir(mode=0o700)
    store.mkdir(mode=0o700)
    seed(store, program)
    (state / "settings.json").write_text(json.dumps(dict(
        cpus=2, memory_gib=2, root_disk_gib=1, volume_disk_gib=1, idle_seconds=0)))
    env = dict(HOME=directory, PATH=os.environ["PATH"])
    docker_env = dict(env, DOCKER_HOST=f"unix://{state / 'docker.sock'}",
                      DOCKER_API_VERSION="1.52")

    def run(binary, environment, *args, data=None, fail=False):
        result = subprocess.run([binary, *args], cwd=home, env=environment, input=data,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        assert bool(result.returncode) == fail, (args, result.stderr)
        return result.stdout

    try:
        run(wick, env, "engine", "start")
        for binary, client_env in ((wick, env), ("docker", docker_env)):
            def cli(*args, **options):
                return run(binary, client_env, *args, **options)

            def image_id(tag):
                return json.loads(cli("image", "inspect", tag))[0]["Id"]

            first = image_id("wick-test")
            second = image_id("wick-missing")
            assert first != second
            cli("tag", "wick-test", "multi:one")
            cli("tag", "wick-test", "multi:alias")
            cli("tag", "wick-missing", "multi:two")
            tags = {"multi:one": first, "multi:alias": first, "multi:two": second}

            data = cli("image", "save", "multi", "multi:one")
            files = contents(data)
            records = json.loads(files["manifest.json"])
            assert len(records) == 2, records
            assert {tag for record in records for tag in record["RepoTags"]} == tags.keys()
            assert records[0]["Layers"] == records[1]["Layers"]
            assert len(files) == 1 + 2 + len(records[0]["Layers"])
            explicit = contents(cli("save", "multi:one", "multi:two"))
            assert len(json.loads(explicit["manifest.json"])) == 2
            assert not cli("save", "multi:one", "absent:missing", fail=True)

            # A bad later record must not publish a valid earlier record's tag.
            records[0]["RepoTags"] = ["multi:unpublished"]
            records[1]["RepoTags"] = ["multi:two"]
            bad = dict(files)
            bad["manifest.json"] = json.dumps(records).encode()
            config = records[1]["Config"]
            bad[config] = b"corrupt"
            cli("load", data=pack(bad), fail=True)
            cli("image", "inspect", "multi:unpublished", fail=True)
            assert image_id("multi:two") == second

            for tag in tags:
                cli("image", "rm", tag)
                cli("image", "inspect", tag, fail=True)
            cli("image", "load", data=data)
            assert {tag: image_id(tag) for tag in tags} == tags
            cli("load", data=data)
            assert {tag: image_id(tag) for tag in tags} == tags
            assert cli("run", "--rm", "--network", "none", "--pull", "never",
                       "multi:one") == b"default\n"
            assert cli("run", "--rm", "--network", "none", "--pull", "never",
                       "--entrypoint", "/bin/test", "multi:two", "archive-two") == b"archive-two\n"
            assert not cli("ps", "-aq")
            for tag in tags:
                cli("image", "rm", tag)
        print("Verified multi-image archives, aliases, shared blobs, malformed load rollback, IDs and guest execution")
    finally:
        run(wick, env, "engine", "stop")
