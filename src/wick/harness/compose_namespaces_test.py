"""Verify service namespace joins and isolation in a disposable Wick VM."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    (home / "compose.yaml").write_text("""
services:
  seed:
    image: busybox:1.37
    ipc: shareable
    shm_size: 1048577
    command: [sh, -c, "echo shared >/dev/shm/token && echo hello >/tmp/index.html && exec httpd -f -h /tmp -p 8080"]
  peer:
    image: busybox:1.37
    ipc: service:seed
    command: [sleep, "120"]
    pre_start:
      - ipc: service:seed
        command: [sh, -c, "echo hook >/dev/shm/hook"]
  netpeer:
    image: busybox:1.37
    network_mode: service:seed
    command: [sleep, "120"]
""")

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=50,
                                input="", capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def compose(*args):
        return run("compose", "-p", "trial", *args)

    def execute(service, *args, fail=False):
        return run("exec", f"trial-{service}-1", *args, fail=fail)

    try:
        run("engine", "start")
        run("pull", "busybox:1.37")
        print(compose("up", "-d"))
        for service in ("seed", "peer"):
            blocks = execute(service, "stat", "-f", "-c", "%b", "/dev/shm")
            assert int(blocks) == 257, (service, blocks)
        for name in ("token", "hook"):
            expected = "shared" if name == "token" else "hook"
            for service in ("seed", "peer"):
                assert execute(service, "cat", "/dev/shm/" + name).strip() == expected
            execute("netpeer", "cat", "/dev/shm/" + name, fail=True)
        for namespace, member, isolated in (
            ("net", "netpeer", "peer"),
            ("ipc", "peer", "netpeer"),
        ):
            identities = [execute(service, "readlink", "/proc/self/ns/" + namespace).strip()
                          for service in ("seed", member, isolated)]
            original, joined, private = identities
            assert original and original == joined != private, (namespace, identities)
        wget = ("wget", "-T", "3", "-qO-", "http://127.0.0.1:8080/")
        assert execute("netpeer", *wget).strip() == "hello"
        execute("peer", *wget, fail=True)
        compose("down", "-t", "1")

        path = home / "compose.yaml"
        path.write_text(path.read_text().replace(
            "  peer:\n", "  peer:\n    network_mode: service:seed\n").replace(
            "- ipc: service:seed", "- ipc: service:seed\n        network_mode: service:seed").replace(
            "echo hook", "wget -T 3 -qO- http://127.0.0.1:8080/"))
        compose("up", "-d")
        for name in ("net", "ipc", "pid"):
            link = "/proc/self/ns/" + name
            seed = execute("seed", "readlink", link)
            peer = execute("peer", "readlink", link)
            assert seed and peer and (seed == peer) == (name != "pid"), name
        assert execute("peer", "cat", "/dev/shm/token").strip() == "shared"
        assert execute("peer", "cat", "/dev/shm/hook").strip() == "hello"
        assert execute("peer", *wget).strip() == "hello"
        compose("down", "-t", "1")
        path.write_text("""
services:
  seed:
    image: busybox:1.37
    command: [sleep, "120"]
    stop_grace_period: 1s
  observer:
    image: busybox:1.37
    pid: service:seed
    command: [sleep, "120"]
    stop_grace_period: 1s
""")
        for args in (("create",), ("up", "--no-start")):
            compose(*args)
            run("start", "trial-observer-1", fail=True)
            compose("start", "observer")
            link = "/proc/self/ns/pid"
            before = {service: compose("ps", "-q", service).strip() for service in ("seed", "observer")}
            first = execute("seed", "readlink", link)
            assert first and execute("observer", "readlink", link) == first
            path.write_text(path.read_text().replace("120", "121", 1))
            compose("up", "-d")
            second = execute("seed", "readlink", link)
            # A released namespace inode can be reused. Check both container
            # identities for replacement and the live namespace for sharing.
            for service, old in before.items():
                new = compose("ps", "-q", service).strip()
                assert old and new and old != new, (service, old, new, first, second)
            assert second and execute("observer", "readlink", link) == second
            compose("down", "-t", "1")
            path.write_text(path.read_text().replace("121", "120", 1))
        pid_project = path.read_text().replace("  seed:\n", "  seed:\n    ipc: shareable\n")
        # Each namespace reference alone must select the provider.
        for join, kind in (("network_mode", "net"), ("ipc", "ipc")):
            path.write_text(pid_project.replace("pid: service:seed", f"{join}: service:seed"))
            compose("create")
            compose("start", "observer")
            link = "/proc/self/ns/" + kind
            assert execute("observer", "readlink", link) == execute("seed", "readlink", link)
            compose("down", "-t", "1")
        for network, ipc in ((True, True), (True, False), (False, True)):
            extra = "    network_mode: service:seed\n" if network else ""
            if ipc:
                extra += "    ipc: service:seed\n"
            path.write_text(pid_project + extra)
            compose("up", "-d")
            for name, shared in (("pid", True), ("ipc", ipc), ("net", network)):
                link = "/proc/self/ns/" + name
                owner = execute("seed", "readlink", link)
                member = execute("observer", "readlink", link)
                assert owner and member and (owner == member) == shared, (extra, name, owner, member)
            compose("down", "-t", "1")
        # Scaling the provider leaves the original namespace owner in place.
        path.write_text(pid_project + "    network_mode: service:seed\n    ipc: service:seed\n")
        compose("up", "-d")
        observer = compose("ps", "-q", "observer").strip()
        compose("up", "-d", "--scale", "seed=2")
        assert observer and observer == compose("ps", "-q", "observer").strip()
        for kind in ("pid", "ipc", "net"):
            link = "/proc/self/ns/" + kind
            first = execute("seed", "readlink", link).strip()
            other = run("exec", "trial-seed-2", "readlink", link).strip()
            joined = execute("observer", "readlink", link).strip()
            assert first and first == joined != other, (kind, first, joined, other)
        # Explicit names can instead select a specific existing replica.
        path.write_text(path.read_text().replace("service:seed", "container:trial-seed-2"))
        compose("up", "-d", "--scale", "seed=2")
        for kind in ("pid", "ipc", "net"):
            link = "/proc/self/ns/" + kind
            other = run("exec", "trial-seed-2", "readlink", link).strip()
            joined = execute("observer", "readlink", link).strip()
            assert other and other == joined, (kind, other, joined)
        compose("down", "-t", "1")
    except Exception:
        print(run("engine", "logs")[-1000:])
        raise
    finally:
        run("engine", "stop")
