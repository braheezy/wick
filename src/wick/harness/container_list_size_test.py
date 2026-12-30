"""Compare list size routing and formatting with pinned Docker on a disposable socket."""
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit

from container_latest_test import Engine


class SizeEngine(Engine):
    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/_ping":
            self.reply(b"OK")
            return
        assert url.path in ("/containers/json", "/v1.52/containers/json"), self.path
        query = parse_qs(url.query)
        self.server.requests.append(query)
        row = dict(Id="a" * 64, Names=["/demo"], Image="alpine", State="running", Status="Up")
        if query.get("size") == ["1"]:
            row.update(SizeRw=self.server.sizes[0], SizeRootFs=self.server.sizes[1])
        self.reply(json.dumps([row]).encode())


def exercise(wick, home):
    sock = home / "api.sock"
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{sock}")
    size = {"size": ["1"]}
    cases = (
        (("container", "ls", "--size"), size, "4.1kB (virtual 8.12MB)"),
        (("container", "list", "-s"), size, "4.1kB (virtual 8.12MB)"),
        (("container", "ps", "--size=true"), size, "4.1kB (virtual 8.12MB)"),
        (("ps", "-asq"), {**size, "all": ["1"]}, "a" * 12),
        (("ps", "-s", "--size=false"), {}, None),
        (("ps", "--size=false", "-s"), size, "4.1kB (virtual 8.12MB)"),
        (("ps", "--format", "{{.Size}}"), size, "4.1kB (virtual 8.12MB)"),
        (("ps", "--size=false", "--format", "{{.Size}}"), {}, "0B"),
        (("ps", "-s", "--latest", "-f", "status=running", "--format", "{{.Size}}"),
         {**size, "limit": ["1"], "filters": ['{"status":{"running":true}}']},
         "4.1kB (virtual 8.12MB)"),
    )
    with socketserver.UnixStreamServer(str(sock), SizeEngine) as server:
        server.requests = []
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            for binary in ("docker", wick):
                server.sizes = (4096, 8123456)
                for args, expected, suffix in cases:
                    server.requests.clear()
                    result = subprocess.check_output([binary, *args], env=env, cwd=home,
                                                     text=True, timeout=10).strip()
                    assert server.requests == [expected], (binary, args, server.requests)
                    if suffix is None:
                        assert "SIZE" not in result and "virtual" not in result, result
                    else:
                        assert result.endswith(suffix), (binary, args, result)
                        if "--format" in args or "-asq" in args:
                            assert result == suffix, (binary, args, result)
                        else:
                            assert result.splitlines()[0].endswith("SIZE"), result
                for counts, expected in (((0, 0), "0B"), ((-1, -1), "-1B"),
                                         ((999999, 9999999999), "1e+03kB (virtual 10GB)")):
                    server.sizes = counts
                    result = subprocess.check_output(
                        [binary, "ps", "-s", "--format", "{{.Size}}"], env=env,
                        cwd=home, text=True, timeout=10).strip()
                    assert result == expected, (binary, counts, result)
                for args in (("--size=bad",), ("--size", "unexpected")):
                    server.requests.clear()
                    result = subprocess.run([binary, "container", "ls", *args], env=env,
                                            cwd=home, capture_output=True, timeout=10)
                    assert result.returncode and not server.requests, (binary, args, result)
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as root:
        exercise(Path(sys.argv[1]).resolve(), Path(root))
    print("Container list size routing and formatting passed")
