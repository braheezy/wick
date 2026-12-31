"""Check Compose cgroup namespaces on an isolated managed Engine."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    project = Path(tmp) / "compose.yaml"
    project.write_text("""
services:
  app:
    image: busybox:1.37
    cgroup: private
    cpus: "0.333333333"
    cpuset: "0-0,0"
    oom_score_adj: -1000
    cgroup_parent: /ci/build
    command: [sleep, "180"]
    stop_grace_period: 1s900ms
    healthcheck:
      test: [CMD-SHELL, "grep -x 0::/ /proc/self/cgroup && grep -x -- -1000 /proc/self/oom_score_adj"]
      interval: 100ms500us
      timeout: 1.25s
      start_period: .01m
      start_interval: 150ms5ns
      retries: 5
  peer:
    image: busybox:1.37
    cgroup: host
    healthcheck: {test: [CMD, echo], disable: true, interval: 2s}
    oom_score_adj: 250
    cpuset: "0-0"
    cpu_period: 50000
    cpu_quota: 150001
    cgroup_parent: /ci/build
    command: [sleep, "180"]
    stop_grace_period: 900ms
""")

    def run(*args):
        return subprocess.check_output([binary, *args], env=env, cwd=tmp, text=True,
                                       timeout=60).strip()

    def compose(*args):
        return run("compose", "-p", "trial", *args)

    def verify(name, mode):
        container = f"trial-{name}-1"
        info = json.loads(run("inspect", container))[0]
        assert info["HostConfig"]["CgroupnsMode"] == mode, info["HostConfig"]
        assert info["Config"]["StopTimeout"] == (1 if name == "app" else 0), info["Config"]
        host = info["HostConfig"]
        if name == "app":
            probe = info["Config"]["Healthcheck"]
            assert probe["Interval"] == 100500000 and probe["Timeout"] == 1250000000, probe
            assert probe["StartPeriod"] == 600000000 and probe["StartInterval"] == 150000005, probe
            assert host["NanoCpus"] == 333333344, host
        else:
            assert info["Config"]["Healthcheck"]["Test"] == ["NONE"]
            assert "Health" not in info["State"] or info["State"]["Health"] is None
            assert (host["CpuPeriod"], host["CpuQuota"]) == (50000, 150001), host
        assert host["CpusetCpus"] == ("0-0,0" if name == "app" else "0-0"), host
        for pid in ("1", "self"):
            allowed = run("exec", container, "grep", "^Cpus_allowed_list:", f"/proc/{pid}/status")
            assert allowed.split() == ["Cpus_allowed_list:", "0"], allowed
        score = -1000 if name == "app" else 250
        assert host["OomScoreAdj"] == score
        for pid in ("1", "self"):
            assert run("exec", container, "cat", f"/proc/{pid}/oom_score_adj") == str(score)
        group = run("exec", container, "cat", "/proc/self/cgroup")
        assert group == run("exec", container, "cat", "/proc/1/cgroup")
        if mode == "private":
            assert group == "0::/", group
        else:
            assert group.startswith("0::/ci/build/work"), group
        return info["Id"]

    try:
        run("engine", "start")
        run("pull", "busybox:1.37")
        compose("up", "--wait", "--wait-timeout", "15")
        app = verify("app", "private")
        peer = verify("peer", "host")
        compose("up", "-d")
        assert verify("app", "private") == app
        assert compose("run", "--rm", "-T", "app", "cat", "/proc/self/cgroup") == "0::/"
        assert compose("run", "--rm", "-T", "app", "cat", "/proc/self/oom_score_adj") == "-1000"
        compose("restart", "app")
        verify("app", "private")
        project.write_text(project.read_text().replace("cgroup: host", "cgroup: private"))
        compose("up", "--wait", "--wait-timeout", "15")
        assert verify("app", "private") == app
        assert verify("peer", "private") != peer
        good = project.read_text()
        for before, after in (("0.333333333", "1.5"), ("150001", "999"), ("150001", str(1 << 44)),
                              ("0-0,0", "0-3,6"), ("0-0,0", "0-0-0"),
                              ("oom_score_adj: -1000", "oom_score_adj: -1001"),
                              ("oom_score_adj: -1000", "mem_swappiness: 25"),
                              ("oom_score_adj: -1000", "oom_kill_disable: true")):
            project.write_text(good.replace(before, after))
            invalid = subprocess.run([binary, "compose", "-p", "trial", "up", "-d"],
                                     cwd=tmp, env=env, capture_output=True, timeout=20)
            assert invalid.returncode != 0, invalid
            assert json.loads(run("inspect", "trial-app-1"))[0]["Id"] == app
        project.unlink()
        compose("restart", "app")
        assert verify("app", "private") == app
        compose("stop", "peer")
        assert not json.loads(run("inspect", "trial-peer-1"))[0]["State"]["Running"]
        project.write_text(good)
        compose("down")
    except Exception:
        print(run("engine", "logs")[-1200:])
        raise
    finally:
        run("engine", "stop")
