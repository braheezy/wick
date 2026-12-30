"""Compare Docker CLI 29.10.2 and Wick on a disposable, offline image store."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import image_fixture


def exercise(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args):
        return subprocess.check_output(args, env=env, cwd=home, text=True, timeout=60).strip()

    store = home / ".wick/store"
    store.parent.mkdir(mode=0o700)
    store.mkdir(mode=0o700)
    image_fixture.seed(store, __file__)
    digest = (store / "ref-wick-test@latest").read_text()
    pinned = digest.replace(":", "=")
    for ref in ("wick-test@dev", "wick-test@" + pinned, "alias@release", "pin@" + pinned):
        (store / ("ref-" + ref)).write_text(digest)

    try:
        plain = run(wick, "images")
        assert run(wick, "image", "ls", "--digests=false") == plain
        assert run(wick, "image", "list", "--digests", "--digests=false") == plain
        assert "DIGEST" not in plain and digest not in plain
        socket = run(wick, "engine", "socket")
        assert socket.startswith(f"unix://{home}/")
        docker = ("docker", "-H", socket)
        info, = json.loads(run(*docker, "image", "inspect", "wick-test"))
        image_id = info["Id"]
        short = image_id[7:19]
        assert digest != image_id
        assert set(info["RepoDigests"]) == {f"{repo}@{digest}" for repo in ("wick-test", "alias", "pin")}
        expected = [f"{repo} {tag} {digest} {short}" for repo, tag in (
            ("wick-test", "latest"), ("wick-test", "dev"), ("alias", "release"), ("pin", "<none>"))]
        other_digest = (store / "ref-wick-missing@latest").read_text()
        other_info, = json.loads(run(*docker, "image", "inspect", "wick-missing"))
        other_id = other_info["Id"][7:19]
        expected.append(f"wick-missing latest {other_digest} {other_id}")
        pattern = "{{.Repository}} {{.Tag}} {{.Digest}} {{.ID}}"
        for prefix in ((wick,), docker):
            rows = run(*prefix, "image", "ls", "--digests", "--format", pattern).splitlines()
            assert sorted(rows) == sorted(expected), rows
            assert run(*prefix, "images", "--digests", "--filter", "reference=alias:release",
                       "--no-trunc", "--format", pattern) == f"alias release {digest} {image_id}"
            assert run(*prefix, "images", "--digests=true", "--filter", "reference=wick-test:dev",
                       "--format", "{{.Digest}}") == digest
            assert run(*prefix, "image", "ls", "--digests", "--filter", "reference=absent",
                       "--format", pattern) == ""
            assert run(*prefix, "images", "--filter", "reference=alias:release",
                       "--format", "{{.Digest}}") == digest
            assert run(*prefix, "images", "--digests", "--filter", "reference=alias:release",
                       "--no-trunc", "--quiet") == image_id
            quiet = run(*prefix, "image", "ls", "--digests", "-q").splitlines()
            assert sorted(quiet) == sorted([short] * 4 + [other_id]), quiet
            header, *rows = run(*prefix, "image", "ls", "--digests").splitlines()
            assert header.split()[:5] == ["REPOSITORY", "TAG", "DIGEST", "IMAGE", "ID"], header
            assert sorted(" ".join(row.split()[:4]) for row in rows) == sorted(expected), rows
    finally:
        run(wick, "engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as root:
        exercise(Path(sys.argv[1]).resolve(), Path(root))
