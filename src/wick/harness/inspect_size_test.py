"""ContainerInspect size on a fresh Wick engine with native and stock clients."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])

    def run(*args, prefix=(wick,), fail=False):
        result = subprocess.run([*prefix, *args], cwd=home, env=env,
                                capture_output=True, text=True, timeout=120)
        assert bool(result.returncode) == fail, (args, result.stdout, result.stderr)
        return result.stdout.strip()

    def sizes(client, container, flag="--size"):
        row, = json.loads(run("container", "inspect", container, flag, prefix=client))
        writable, root = row["SizeRw"], row["SizeRootFs"]
        assert type(writable) is int and type(root) is int and 0 <= writable <= root, row
        return writable, root

    def omitted(client, container, *flags):
        row, = json.loads(run("container", "inspect", *flags, container, prefix=client))
        assert "SizeRw" not in row and "SizeRootFs" not in row, row

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        clients = ((wick,), docker)
        run("volume", "create", "size-data")
        container = run("container", "create", "--name", "size-test",
                        "-v", "size-data:/data", "alpine", "sleep", "300")
        created = sizes(clients[0], container)
        assert created[0] == 0 and created[1] > 0, created
        for client in clients:
            assert sizes(client, "size-test", "-s") == created
            assert sizes(client, container, "--size=true") == created
            omitted(client, container)
            omitted(client, container, "--size=false")
            assert run("container", "inspect", "-s", "-f", "{{.SizeRw}}",
                       container, prefix=client) == "0"
            run("container", "inspect", "-s", "does-not-exist", prefix=client, fail=True)
        run("start", container)
        baseline = sizes(clients[0], container)
        run("exec", container, "sh", "-c",
            "dd if=/dev/zero of=/tmp/wick-size bs=4096 count=1 && "
            "ln /tmp/wick-size /tmp/wick-size-link && "
            "ln -s /tmp/wick-size /tmp/wick-size-sym")
        changed = sizes(clients[0], container)
        delta = 4096 + len("/tmp/wick-size")
        assert changed == (baseline[0] + delta, baseline[1] + delta), (baseline, changed)
        run("exec", container, "sh", "-c", "dd if=/dev/zero of=/data/ignored bs=4096 count=2")
        for client in clients:
            assert sizes(client, container) == changed
            omitted(client, container, "--size=false")
        run("pause", container)
        for client in clients:
            assert sizes(client, container) == changed
        run("unpause", container)
        peer = run("create", "alpine", "sleep", "300")
        for client in clients:
            rows = json.loads(run("container", "inspect", "-s", container, peer, prefix=client))
            assert [(row["SizeRw"], row["SizeRootFs"]) for row in rows] == [changed, created]
        run("rm", peer)
        run("stop", "-t", "0", container)
        for client in clients:
            assert sizes(client, container) == changed
        run("start", container)
        for client in clients:
            assert sizes(client, container) == changed
        run("exec", container, "rm", "/tmp/wick-size", "/tmp/wick-size-link", "/tmp/wick-size-sym")
        assert sizes(clients[0], container) == baseline
        run("rm", "-f", container)
        next_container = run("create", "alpine", "sleep", "300")
        assert sizes(clients[1], next_container) == created
        run("rm", next_container)
        run("volume", "rm", "size-data")
    finally:
        run("engine", "stop")
    print("Verified inspect size flags, lifecycle, hardlinks, symlinks, volume exclusion and slot reuse")
