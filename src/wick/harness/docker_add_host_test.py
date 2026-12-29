"""Compare Docker add-host flags, guest hosts files and inspect through Wick."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"], WICK_TEST_SECRET="fixture-secret")
    root = Path(home)
    config = root / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, prefix=(wick,), fail=False, timeout=90):
        result = subprocess.run([*prefix, *args], cwd=root, env=env, text=True,
                                capture_output=True, timeout=timeout)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout.strip()

    for invalid in ("no-separator", ":127.0.0.1", "name:192.0.2.256", "name:[::1",
                    "name:[host-gateway]", "name\nother:127.0.0.1", "name=::1\n#"):
        run("create", "--add-host", invalid, "alpine", fail=True, timeout=10)
    run("create", *("--add-host=one:192.0.2.1",) * 65, "alpine", fail=True, timeout=10)
    large = "example." * 20 + "test:192.0.2.1"
    run("create", *(f"--add-host={large}",) * 64, "alpine", fail=True, timeout=10)
    assert not (root / ".wick").exists()

    flags = ("--add-host=v4.test=192.0.2.10", "--add-host", "v6.test:[0:0:0:0:0:0:0:1]",
             "--add-host", "v4.test:192.0.2.11", "--add-host", "bracket.test=[127.0.0.2]")
    expected = ["v4.test:192.0.2.10", "v6.test:0:0:0:0:0:0:0:1",
                "v4.test:192.0.2.11", "bracket.test:127.0.0.2"]
    records = {"192.0.2.10\tv4.test", "0:0:0:0:0:0:0:1\tv6.test",
               "192.0.2.11\tv4.test", "127.0.0.2\tbracket.test"}

    def check_hosts(output):
        assert records <= set(output.splitlines()), output

    def inspect(container, prefix):
        return json.loads(run("inspect", container, prefix=prefix))[0]["HostConfig"]["ExtraHosts"]

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        run("network", "create", "host-fixture")
        for client in ((wick,), docker):
            check_hosts(run("run", "--rm", "--network", "none", *flags, "alpine",
                            "cat", "/etc/hosts", prefix=client))
            container = run("container", "create", "--network", "none", *flags,
                            "alpine", "cat", "/etc/hosts", prefix=client)
            assert inspect(container, client) == expected
            run("start", container, prefix=client)
            assert run("wait", container, prefix=client) == "0"
            check_hosts(run("logs", container, prefix=client))
            run("rm", container, prefix=client)

            container = run("container", "run", "-d", "--network", "host-fixture",
                            "--add-host=router:host-gateway", *flags, "alpine",
                            "sleep", "300", prefix=client)
            assert inspect(container, client) == ["router:host-gateway", *expected]
            output = run("exec", container, "cat", "/etc/hosts", prefix=client)
            check_hosts(output)
            assert "10.74.0.1\trouter" in output.splitlines(), output
            run("rm", "-f", container, prefix=client)

            run("create", "--network", "none", "--add-host=router:host-gateway",
                "alpine", fail=True, prefix=client)
            assert "v4.test" not in run("run", "--rm", "--network", "none",
                                        "alpine", "cat", "/etc/hosts", prefix=client)

        run("volume", "create", "hosts-volume")
        for client in ((wick,), docker):
            run("create", "--network", "none", *flags, "-v", "hosts-volume:/etc/hosts",
                "alpine", fail=True, prefix=client)
        run("volume", "rm", "hosts-volume")
        assert run("run", "--rm", "alpine", "echo", "--add-host", "guest") == "--add-host guest"
        check_hosts(run("run", "--rm", "--network", "none", *flags,
                        "--secret", "id=probe,env=WICK_TEST_SECRET", "alpine", "sh", "-ec",
                        'test "$(cat /run/secrets/probe)" = fixture-secret && cat /etc/hosts'))
        assert not run("ps", "-aq")
        run("network", "rm", "host-fixture")
    finally:
        run("engine", "stop")
    print("Verified Docker add-host, IPv4/IPv6, gateway, inspect, mount conflicts, secrets and cleanup")
