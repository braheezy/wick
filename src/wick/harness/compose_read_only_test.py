"""Exercise Docker API v1.52 HostConfig.ReadonlyRootfs and Tmpfs on a disposable Wick engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(binary, home):
    env = dict(PATH=os.environ["PATH"], HOME=str(home))
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args):
        result = subprocess.run([binary, *args], cwd=home, env=env, timeout=120,
                                text=True, capture_output=True)
        if result.returncode:
            raise RuntimeError((args, result.stdout, result.stderr))
        return result.stdout

    def inspect(name):
        return json.loads(run("inspect", name))[0]

    stack = ("compose", "-p", "rootcheck")
    app = "rootcheck-app-1"
    peer = "rootcheck-peer-1"
    image = "busybox:1.37"
    (home / "compose.yaml").write_text(f"""services:
  app:
    image: {image}
    command: [sleep, "300"]
    read_only: true
    volumes: ["data:/data"]
  peer:
    image: {image}
    command: [sleep, "300"]
volumes: {{data: {{}}}}
""")
    denied = """if msg=$(touch /tmp/root-test 2>&1); then exit 1; fi
echo "$msg" | grep -i 'read-only file system'"""
    try:
        run(*stack, "up", "-d")
        first = inspect(app)
        stable = inspect(peer)["Id"]
        assert first["HostConfig"]["ReadonlyRootfs"] is True
        run("exec", app, "sh", "-ec", denied + "; echo saved >/data/check")
        run(*stack, "up", "-d")
        assert inspect(app)["Id"] == first["Id"]
        override = home / "compose.override.yaml"
        override.write_text("services: {app: {tmpfs: /tmp}}\n")
        run(*stack, "up", "-d")
        scratch = inspect(app)
        assert scratch["Id"] != first["Id"] and inspect(peer)["Id"] == stable
        assert scratch["HostConfig"]["Tmpfs"] == {"/tmp": ""}
        assert scratch["HostConfig"]["ReadonlyRootfs"] is True
        run("exec", app, "sh", "-ec", "touch /tmp/check && grep -q saved /data/check")
        override.write_text("services: {app: {tmpfs: [/tmp]}}\n")
        run(*stack, "up", "-d")
        assert inspect(app)["Id"] == scratch["Id"]
        run("exec", app, "test", "-f", "/tmp/check")
        override.write_text("services: {app: {read_only: false}}\n")
        run(*stack, "up", "-d")
        changed = inspect(app)
        assert changed["Id"] != scratch["Id"] and inspect(peer)["Id"] == stable
        assert changed["HostConfig"]["ReadonlyRootfs"] is False
        run("exec", app, "sh", "-ec", "test ! -e /tmp/check && touch /tmp/root-test && grep -q saved /data/check")
        base = home / "compose.yaml"
        base.write_text(base.read_text().replace("    read_only: true", """    read_only: true
    tmpfs: "/private:size=1m"
    dns: 192.0.2.53
    dns_search: example.test"""))
        override.write_text("""services:
  app:
    read_only: false
    storage_opt: {size: '8388607'}
    dns: ["", 192.0.2.54, 192.0.2.53]
    dns_search: [example.test, svc.test]
    tmpfs: ["/private:size=4194303,mode=0700,uid=65534", "/run:mode=0755,uid=65534,gid=456,nodev,noexec,nosuid"]
    volumes:
      - {type: tmpfs, target: /scratch/cache, tmpfs: {size: 2097151, mode: 0777}}
      - {type: tmpfs, target: /locked, read_only: true}
    shm_size: 2097151
""")
        run(*stack, "up", "-d")
        capped = inspect(app)
        assert capped["Id"] != changed["Id"] and inspect(peer)["Id"] == stable
        assert capped["HostConfig"]["Dns"] == ["192.0.2.53", "192.0.2.54"]
        peer_ip = inspect(peer)["NetworkSettings"]["Networks"]["rootcheck_default"]["IPAddress"]
        assert peer_ip and peer_ip in run("exec", app, "nslookup", "peer.")
        assert capped["HostConfig"]["ShmSize"] == 2097151
        assert capped["HostConfig"]["StorageOpt"] == {"size": "8388607"}
        run("exec", app, "sh", "-ec", """
test "$(grep '^nameserver ' /etc/resolv.conf)" = "nameserver 10.74.0.1"
grep -Fxq 'search example.test svc.test' /etc/resolv.conf
test "$(stat -c %a /private)" = 700
test "$(stat -c %a /run)" = 755
test "$(stat -c %a /scratch/cache)" = 777
test "$(stat -c %u:%g /run)" = 65534:456
if touch /locked/file; then exit 1; fi
touch /run/transient
touch /scratch/cache/transient
echo kept >/tmp/root-test
for path in /private /scratch/cache /dev/shm /tmp; do
  case "$path" in
    /private) blocks=64 ;;
    /scratch/cache|/dev/shm) blocks=32 ;;
    /tmp) blocks=128 ;;
  esac
  if msg=$(dd if=/dev/zero of="$path/large" bs=65536 count=$((blocks+1)) 2>&1); then exit 1; fi
  echo "$msg" | grep -qi 'no space left'
  test "$(stat -c %s "$path/large")" -gt 0
  rm "$path/large"
done
""")
        run(*stack, "restart", "app")
        run("exec", app, "grep", "kept", "/tmp/root-test")
        run("exec", app, "sh", "-ec", "test ! -e /run/transient && test ! -e /scratch/cache/transient")
        run(*stack, "down", "-v")
        run("run", "--rm", "--read-only", image, "sh", "-ec", denied)
        run("run", "--rm", "--read-only", "--tmpfs", "/tmp", image, "touch", "/tmp/check")
        run("create", "--name", "scratch", "--tmpfs=/tmp", image, "sleep", "60")
        assert inspect("scratch")["HostConfig"]["Tmpfs"] == {"/tmp": ""}
        run("start", "scratch")
        run("exec", "scratch", "test", "!", "-e", "/tmp/check")
        run("rm", "-f", "scratch")
        run("run", "--rm", "--read-only=false", image, "touch", "/tmp/root-test")
        run("create", "--name", "checkroot", "--read-only", image, "sleep", "60")
        assert inspect("checkroot")["HostConfig"]["ReadonlyRootfs"] is True
        run("start", "checkroot")
        run("exec", "checkroot", "sh", "-ec", denied)
        run("rm", "-f", "checkroot")
    finally:
        run("engine", "stop")
    print("Verified private tmpfs, root protection, volume writes, selective recreation, run and create")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp))
