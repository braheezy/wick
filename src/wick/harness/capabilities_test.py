"""Check opt-in capability sets and restrictions in a disposable VM."""
import json
import os
from pathlib import Path
import shutil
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

    def check(mask, *command):
        status = run(*command, "cat", "/proc/self/status")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        for key in ("CapBnd", "CapPrm", "CapEff", "CapAmb", "CapInh"):
            assert int(fields[key], 16) == mask, (key, mask, fields[key])
        assert fields["NoNewPrivs"].strip() == "1"
        assert fields["Seccomp"].strip() == "2"

    image = "busybox:1.37"
    stack = ("compose", "-p", "trial")
    name = "trial-app-1"
    mask = (1 << 12) | (1 << 23) | (1 << 25)
    fixture = home / "compose.yaml"
    fixture.write_text("""services:
  app:
    image: busybox:1.37
    cap_add: [NET_ADMIN, sys_nice, CAP_SYS_TIME, NET_ADMIN]
    cap_drop: [ALL]
    command: ["sleep", "180"]
""")
    try:
        run("engine", "start")
        run("pull", image)
        run(*stack, "up", "-d")
        cfg = json.loads(run("inspect", name))[0]["HostConfig"]
        assert cfg["CapAdd"] == ["NET_ADMIN", "SYS_NICE", "SYS_TIME"], cfg
        assert cfg["CapDrop"] == ["ALL"]
        main_status = run("exec", name, "cat", "/proc/1/status")
        assert f"CapEff:\t{mask:016x}" in main_status, main_status
        check(mask, "exec", name)
        check(0, "exec", "-u", "root", name)
        run("exec", name, "ifconfig", "lo", "mtu", "65000")
        run("exec", name, "nice", "-n", "-1", "true")
        run("exec", name, "ip", "route", "show")
        run("exec", name, "ip", "route", "add", "192.0.2.0/24", "dev", "lo", fail=True)
        run("restart", "-t", "0", name)
        check(mask, "exec", name)
        run(*stack, "down", "-t", "0")
        check(0, "run", "--rm", image)
        check(1 << 10, "run", "--rm", "--cap-add=net_bind_service", "--cap-drop", "ALL", image)
        if shutil.which("docker"):
            socket = run("engine", "socket").strip()
            docker = ["docker", "-H", socket]
            subprocess.run([*docker, "run", "-d", "--name", "stock", "--cap-add", "SYS_NICE",
                            image, "sleep", "120"], env=env, check=True, timeout=45)
            check(1 << 23, "exec", "stock")
            run("rm", "-f", "stock")
        for cap in ("ALL", "SYS_ADMIN", "invalid"):
            run("create", "--cap-add", cap, image, "true", fail=True)
        run("run", "--rm", image, "ifconfig", "lo", "mtu", "65000", fail=True)
    except Exception:
        print(run("ps", "-a"))
        print(run("engine", "logs")[-1200:])
        raise
    finally:
        run("engine", "stop")
