"""Exercise Compose process settings on a disposable Wick socket with cached Alpine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time

wick, socket, image = sys.argv[1:]
env = dict(HOME=os.environ["HOME"], PATH=os.environ["PATH"],
           DOCKER_HOST="unix://" + str(Path(socket).resolve()))
env["WICK_TEST_TEXT"] = "from-env"
checks = """
test "$(cat /inline)" = key=value
test "$(stat -c '%u:%g:%a' /inline)" = 1000:1001:444
test "$(/tool)" = executable
test "$(cat /etc/app.cfg)" = from-env
! touch /inline
test "$(ulimit -Sn)" = 4096
test "$(ulimit -Hn)" = 8192
test "$(cat /proc/self/oom_score_adj)" = 250
grep -Eq '^Cpus_allowed_list:[[:space:]]+0$' /proc/self/status
test "$(umask)" = 0027
test "$(hostname)" = web.example.test
grep -Fq 'web.example.test web' /etc/hosts
grep -Fxq 'search svc.example.test example.test' /etc/resolv.conf
grep -Fxq 'options ndots:1 timeout:2' /etc/resolv.conf
id -G | tr ' ' '\\n' | grep -qx 1234
"""
script = """set -e
test "$$" -gt 1
trap 'exit 41' USR1
""" + checks + """
echo ready
while :; do sleep 0.1; done
"""


def run(*args):
    return subprocess.check_output([wick, *args], env=env, cwd=directory,
                                   text=True, timeout=45).strip()


def check_export(label):
    archive = Path(directory, label + ".tar")
    run(*compose, "export", "--output", str(archive), "app")
    with tarfile.open(archive) as stream:
        members = {m.name: m for m in stream}
        assert members["bin/sh"].issym()
        assert members["bin/busybox"].size > 0
        assert not any(key.startswith(("proc/", "sys/")) for key in members)
        for key in ("inline", "tool", "etc/app.cfg"):
            assert key not in members or members[key].size == 0, key


with tempfile.TemporaryDirectory() as directory:
    name = "process-" + Path(directory).name
    compose = ["compose", "-p", name]
    service = {
        "image": image, "container_name": name, "init": True,
        "entrypoint": ["/bin/sh", "-c", script.replace("$", "$$")],
        "configs": [{"source": "inline", "uid": "1000", "gid": "1001", "mode": "444"},
                    {"source": "tool", "mode": "555"},
                    {"source": "values", "target": "/etc/app.cfg"}],
        "hostname": "web", "domainname": "example.test", "expose": [80, "80-82", "53/udp"],
        "dns_search": ["svc.example.test", "example.test"],
        "dns_opt": ["ndots:1", "timeout:2"],
        "group_add": ["1234"], "umask": "0027",
        "cpuset": "0", "oom_score_adj": 250, "mem_limit": "64M", "memswap_limit": "64M",
        "sysctls": {"net.core.somaxconn": "512", "net.ipv4.tcp_max_syn_backlog": "2048",
                    "net.ipv4.ip_local_port_range": "40000 65535",
                    "net.ipv4.ip_unprivileged_port_start": "35000",
                    "net.ipv4.tcp_tw_reuse": "2", "net.ipv4.tcp_syn_retries": "5",
                    "net.ipv4.tcp_synack_retries": "4", "net.ipv4.tcp_retries2": "10",
                    "net.ipv4.tcp_slow_start_after_idle": "0"},
        "ulimits": {"nofile": {"soft": 4096, "hard": 8192}},
        "stop_signal": "SIGUSR1", "stop_grace_period": "3s",
    }
    Path(directory, "compose.yaml").write_text(json.dumps({"services": {"app": service}, "configs": {
        "inline": {"content": "key=value"}, "tool": {"content": "#!/bin/sh\necho executable\n"},
        "values": {"environment": "WICK_TEST_TEXT"}}}))
    try:
        run(*compose, "up", "-d")
        for _ in range(50):
            if "ready" in run("logs", name):
                break
            time.sleep(0.1)
        else:
            raise AssertionError(run("logs", name))
        inspected = json.loads(run("inspect", name))[0]
        targets = ["80/tcp", "81/tcp", "82/tcp", "53/udp"]
        assert inspected["Config"]["ExposedPorts"] == dict.fromkeys(targets, {})
        assert inspected["NetworkSettings"]["Ports"] == dict.fromkeys(targets)
        assert not run("port", name).strip()
        host = inspected["HostConfig"]
        assert host["Init"] and host["GroupAdd"] == ["1234"], host
        assert host["Umask"] == 0o027, host
        assert host["CpusetCpus"] == "0" and host["OomScoreAdj"] == 250 and host["MemorySwap"] == 64 << 20, host
        assert host["Sysctls"] == service["sysctls"], host
        assert host["Ulimits"] == [{"Name": "nofile", "Soft": 4096, "Hard": 8192}], host
        run(*compose, "exec", "-T", "app", "/bin/sh", "-ec", checks)
        report = run(*compose, "top", "app")
        assert report.startswith("SERVICE  #") and "sleep" in report, report
        check_export("live")
        run(*compose, "stop")
        check_export("stopped")
        state = json.loads(run("inspect", name))[0]["State"]
        assert state["ExitCode"] == 41, state
    finally:
        run(*compose, "down")
