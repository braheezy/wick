"""ContainerInspect and ContainerList sizes on a disposable Wick engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import quote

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

    def listed(socket, query):
        return json.loads(run("--fail", "--silent", "--unix-socket",
                              socket.removeprefix("unix://"),
                              f"http://localhost/v1.52/containers/json{query}",
                              prefix=("curl",)))

    def list_sizes(socket, query):
        return {row["Id"]: (row["SizeRw"], row["SizeRootFs"])
                for row in listed(socket, query)}

    try:
        run("pull", "alpine")
        socket = run("engine", "socket")
        docker = ("docker", "-H", socket)
        clients = ((wick,), docker)
        run("volume", "create", "size-data")
        container = run("container", "create", "--name", "size-test",
                        "-v", "size-data:/data", "alpine", "sleep", "300")
        created = sizes(clients[0], container)
        assert created[0] == 0 and created[1] > 0, created
        assert list_sizes(socket, "?size=1") == {}
        assert list_sizes(socket, "?all=1&size=1") == {container: created}
        for query in ("?all=1", "?all=1&size=false"):
            row, = listed(socket, query)
            assert "SizeRw" not in row and "SizeRootFs" not in row, row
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
        assert list_sizes(socket, "?size=1") == {container: changed}
        for client in clients:
            assert sizes(client, container) == changed
        run("unpause", container)
        peer = run("create", "alpine", "sleep", "300")
        assert list_sizes(socket, "?all=1&size=1") == {container: changed, peer: created}
        assert list_sizes(socket, "?size=1") == {container: changed}
        assert list_sizes(socket, "?limit=1&size=1") == {peer: created}
        filters = quote(json.dumps({"name": {"size-test": True}}))
        assert list_sizes(socket, f"?all=1&size=1&filters={filters}") == {container: changed}
        pattern = "{{.Names}} {{.Size}}"
        outputs = [run("container", "ls", "-as", "--format", pattern, prefix=client)
                   for client in clients]
        assert sorted(outputs[0].splitlines()) == sorted(outputs[1].splitlines()), outputs
        for client in clients:
            rows = json.loads(run("container", "inspect", "-s", container, peer, prefix=client))
            assert [(row["SizeRw"], row["SizeRootFs"]) for row in rows] == [changed, created]
        run("rm", peer)
        run("stop", "-t", "0", container)
        assert list_sizes(socket, "?all=1&size=1") == {container: changed}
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
        assert list_sizes(socket, "?all=1&size=1") == {next_container: created}
        run("rm", next_container)
        run("volume", "rm", "size-data")
    finally:
        run("engine", "stop")
    print("Verified inspect and list sizes, lifecycle, hardlinks, symlinks, volume exclusion and slot reuse")
