"""Verify ContainerList filter composition against a disposable Wick engine."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def check(expected, *filters):
        flags = [arg for value in filters for arg in ("--filter", value)]
        actual = run("ps", "-a", "--format", "{{.Names}}", *flags).splitlines()
        assert sorted(actual) == sorted(expected.split()), (filters, expected, actual)

    try:
        first = run("run", "-d", "--name", "app-one", "--network", "wick",
                    "--label", "role=web", "-p", "127.0.0.1::8080",
                    "-v", "state:/cache", "alpine", "sleep", "120").strip()
        run("run", "-d", "--name", "app-two", "alpine", "sh", "-c", "exit 7")
        assert run("wait", "app-two").strip() == "7"
        names = ("--format", "{{.Names}}")
        assert run("container", "ls", "--last", "1", *names).splitlines() == ["app-two"]
        assert run("ps", "-n2", *names).splitlines() == ["app-two", "app-one"]
        assert run("container", "ls", "--latest", *names).splitlines() == ["app-two"]
        assert run("ps", "-l", "-f", "status=running", "-q").strip() == first[:12]
        assert run("ps", "--latest=false", *names).splitlines() == ["app-one"]
        assert run("ps", "-l", "-n2", *names).splitlines() == ["app-two", "app-one"]
        assert run("ps", "--last=1", "-f", "status=running", "-q").strip() == first[:12]
        for count in ("0", "-1"):
            assert run("ps", "--last", count, *names).splitlines() == ["app-one"]
        run("container", "ls", "--last", "bad", fail=True)
        host = run("port", "app-one", "8080").strip().split(":")[-1]
        check("app-one app-two", "name=app")
        check("app-one", "name=^/app-one$")
        check("app-two", "name=^app-.*o$")
        check("app-one", "id=" + first[:12])
        check("app-two", "name=one", "name=two", "exited=7")
        check("", "exited=0")
        check("app-one", "status=running", "label=role=web", "health=none")
        check("app-one app-two", "ancestor=docker.io/library/alpine:latest")
        check("", "ancestor=busybox")
        check("app-one", "network=wick", "volume=state")
        check("app-one", "volume=/cache")
        check("app-one", "publish=" + host)
        check("app-one", "expose=8079-8081/tcp")
        check("", "publish=" + host + "/udp")
        check("app-one", "before=app-two")
        check("app-two", "since=" + first[:12])
        for bad in ("expose=80-70", "health=unknown", "before=missing", "unknown=foo"):
            run("ps", "-a", "--filter", bad, fail=True)
        # Reuse an earlier slot so reversing the pool cannot pass as creation order.
        run("rm", "-f", "app-one")
        run("create", "--name", "app-three", "alpine", "true")
        assert run("container", "ls", "-an2", *names).splitlines() == ["app-three", "app-two"]
        assert run("container", "list", "-l", *names).splitlines() == ["app-three"]
    finally:
        run("engine", "stop")
