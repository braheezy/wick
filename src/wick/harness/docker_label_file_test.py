"""Compare Docker label-file parsing and container metadata through Wick."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], WICK_HOST="host", WICK_FILE_HOST="ignored", WICK_TEST_SECRET="fixture-secret")
    root = Path(home)
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')
    (root / "first.labels").write_bytes(("\ufeff  # comment\r\n"
        "\u00a0wick.unicode=unicode\r\nwick.file=first\nWICK_HOST\nWICK_FILE_HOST\nwick.bare\n"
        "wick.empty=\nwick.explicit-bare=file\nwick.quoted='literal'\nwick.dollar=$WICK_HOST\n"
        "wick.spaces=  two words  \nwick.hash=value # literal\nwick.override=first\n").encode())
    (root / "second.labels").write_text("wick.file=second\nwick.override=second\nwick.equals=a=b\n")
    (root / "bad-key.labels").write_text("BAD KEY=value\n")
    (root / "bad-utf8.labels").write_bytes(b"BAD=\xff\n")
    (root / "long-line.labels").write_text("LONG=" + "x" * (64 * 1024) + "\n")
    (root / "large.labels").write_text("#" * (256 * 1024 + 1))
    (root / "oversized-map.labels").write_text("large=" + "x" * 4096)
    (root / "too-many.labels").write_text("".join(f"label.{i}=x\n" for i in range(129)))
    (root / "reserved.labels").write_text("com.docker.compose.project=forged\n")
    os.mkfifo(root / "pipe.labels")

    def run(*args, prefix=(wick,), fail=False, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=timeout)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    for path in ("missing.labels", "bad-key.labels", "bad-utf8.labels", "long-line.labels",
                 "large.labels", "oversized-map.labels", "too-many.labels", "pipe.labels"):
        run("create", "--label-file", path, "alpine", fail=True, timeout=10)
    run("run", "-l", "bad key=x", "alpine", fail=True, timeout=10)
    assert not (root / ".wick").exists()

    flags = ("-l", "wick.override=explicit", "--label-file", "first.labels",
             "--label-file=second.labels", "-l", "wick.explicit-bare", "-l", "WICK_HOST")
    expected = {"wick.unicode": "unicode", "wick.file": "second", "wick.empty": "",
                "wick.quoted": "'literal'", "wick.dollar": "$WICK_HOST", "wick.spaces": "  two words  ",
                "wick.hash": "value # literal", "wick.override": "explicit", "wick.equals": "a=b",
                "wick.explicit-bare": "", "WICK_HOST": ""}

    def check_labels(container, prefix):
        labels = json.loads(run("inspect", container, prefix=prefix))[0]["Config"]["Labels"]
        assert labels == expected, labels
        assert run("ps", "-aq", "--no-trunc", "--filter", "label=wick.override=explicit",
                   prefix=prefix) == container

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        for client in ((wick,), docker):
            assert run("run", "--rm", *flags, "alpine", "echo", "ok", prefix=client) == "ok"
            container = run("container", "create", *flags, "alpine", "true", prefix=client)
            check_labels(container, client)
            run("rm", container, prefix=client)
            container = run("container", "run", "-d", *flags, "alpine", "sleep", "300", prefix=client)
            check_labels(container, client)
            run("rm", "-f", container, prefix=client)
        run("create", "--label-file=reserved.labels", "alpine", fail=True)
        assert run("run", "--rm", "alpine", "echo", "--label-file", "guest.labels") == "--label-file guest.labels"
        # Confirm the foreground fast path transmits labels, including with secrets.
        with subprocess.Popen([wick, "run", "--rm", *flags, "--secret", "id=probe,env=WICK_TEST_SECRET",
                               "alpine", "sh", "-ec",
                               'test "$(cat /run/secrets/probe)" = fixture-secret && sleep 10'],
                              cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
            try:
                for _ in range(100):
                    container = run("ps", "-q", "--no-trunc", "--filter", "label=wick.override=explicit")
                    if container or child.poll() is not None:
                        break
                    time.sleep(0.1)
                assert container, child.communicate(timeout=15)
                check_labels(container, (wick,))
                stdout, stderr = child.communicate(timeout=20)
                assert child.returncode == 0, (stdout, stderr)
            finally:
                if child.poll() is None:
                    child.kill()
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified Docker label files, precedence, inspect, filters, secrets and cleanup")
