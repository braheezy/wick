"""Hardware probe. The only Docker endpoint used belongs to this temporary VM."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import fixture


def cpu_seconds(pid):
    value = subprocess.check_output(["ps", "-p", str(pid), "-o", "time="], text=True).strip()
    minutes, seconds = value.split(":")
    return int(minutes) * 60 + float(seconds)


def exercise(root, host, wick, vm_pid):
    env = dict(PATH=os.environ["PATH"], HOME=str(root), DOCKER_HOST=host,
               DOCKER_CONFIG=str(root / "config"))

    def run(*cmd):
        result = subprocess.run(cmd, env=env, cwd=root, capture_output=True, text=True, timeout=60)
        if result.returncode:
            raise RuntimeError(cmd, result.returncode, result.stdout[-600:], result.stderr[-600:])
        return result.stdout

    def compose(*args):
        return run(wick, "compose", *args)

    def agent(check):
        # The workload metadata collector starts asynchronously. Let the
        # first discovery finish before sampling container gauges.
        for _ in range(6):
            result = run("docker", "exec", "trial-observer-1", "agent", "check", check, "--table")
            if check != "container" or "Metric Samples: Last Run: 0," not in result:
                return result
        raise AssertionError("Agent discovery never returned container samples")

    run("docker", "pull", "alpine")
    app = dict(image="alpine", network_mode="none", command="sleep 300",
               labels={"private": "secret-label", "com.datadoghq.tags.service": "sample"},
               environment={"PRIVATE": "secret-env"})
    observer = dict(image="ddprobe", network_mode="none", extra_hosts=["localhost=127.0.0.1"],
                    volumes=["/var/run/docker.sock:/var/run/docker.sock:ro",
                             "/proc:/host/proc:ro", "/sys:/host/sys:ro",
                             "/sys/fs/cgroup:/host/sys/fs/cgroup:ro"])
    project = root / "compose.yaml"
    project.write_text(json.dumps(dict(name="trial", services=dict(api=app))))
    compose("-p", "unrelated", "up", "-d")
    project.write_text(json.dumps(dict(name="trial", services=dict(api=app, observer=observer))))
    try:
        compose("-p", "unrelated", "up", "-d")
    except RuntimeError as exc:
        assert "no read-only monitoring grant" in str(exc), exc
    else:
        raise AssertionError("unrelated project accepted")
    bad = dict(observer, volumes=["/proc:/host/proc"])
    project.write_text(json.dumps(dict(name="trial", services=dict(api=app, observer=bad))))
    try:
        compose("up", "-d")
    except RuntimeError as exc:
        assert "requires read-only guest monitoring mounts" in str(exc), exc
    else:
        raise AssertionError("writable procfs accepted")
    assert "trial-api" not in compose("ps")
    project.write_text(json.dumps(dict(name="trial", services=dict(api=app, observer=observer))))
    compose("up", "-d")
    assert "create " not in compose("up", "-d")
    exec_agent = ("docker", "exec", "trial-observer-1")
    assert "7.67.0" in run(*exec_agent, "agent", "version")
    run(*exec_agent, "test", "-S", "/var/run/docker.sock")
    for path in ("/host/proc/meminfo", "/host/sys/devices/system/cpu/online",
                 "/host/sys/fs/cgroup/pids.current"):
        assert run(*exec_agent, "cat", path).strip()
        run(*exec_agent, "test", "!", "-w", path)
    assert "sleep" in run(*exec_agent,"cat","/host/proc/1/comm")
    first = agent("container")
    assert "wick_project:trial" in first and "wick_service:api" in first and "service:sample" in first, first
    assert "unrelated" not in first and "secret-" not in first
    assert "container.memory.usage" in first, first
    run("docker", "exec", "trial-api-1", "sh", "-c", "sleep 90 </dev/null >/dev/null 2>&1 &")
    second = agent("container")
    assert any(line.split()[3] == "2" for line in second.splitlines()
               if "container.pid.thread_count " in line), second
    assert "9223372036" not in second
    print("Agent detected the scoped service, tags, memory and live PID change")
    start = time.monotonic()
    cpu = cpu_seconds(vm_pid)
    time.sleep(3)
    used = cpu_seconds(vm_pid) - cpu
    print(f"Idle VM CPU {100 * used / (time.monotonic() - start):.2f}% of one core")
    run("docker", "restart", "-t", "0", "trial-observer-1")
    run(*exec_agent, "test", "-S", "/var/run/docker.sock")
    assert "wick_service:api" in agent("container")
    run("docker", "rm", "-f", "trial-api-1")
    after = agent("docker")
    assert "trial-api" not in after and "docker.service_up" in after, after
    assert any(line.split()[3] == "0" for line in after.splitlines()
               if "docker.containers.running.total " in line), after
    assert "unrelated-api" in compose("-p", "unrelated", "ps")
    compose("down", "-t", "0")
    project.write_text(json.dumps(dict(name="trial", services=dict(api=app))))
    compose("-p", "unrelated", "down", "-t", "0")
    print("Verified removal and cross-project isolation")


def main(probe, wick, staging, kernel, cache):
    if not __debug__:
        raise RuntimeError("enable assertions")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, tempfile.TemporaryDirectory(dir=staging) as stage:
        root = Path(tmp)
        (root / "store").mkdir()
        fixture.build(Path(cache), root / "store")
        log = root / "vm.log"
        cmd = [probe, stage, kernel, "slots=8", "monitor=trial", f"store={root / 'store'}"]
        with log.open("w") as output, subprocess.Popen(cmd, stdout=output, stderr=subprocess.STDOUT) as vm:
            try:
                for _ in range(200):
                    text = log.read_text(errors="replace")
                    if "DOCKER_HOST=" in text:
                        host = text.split("DOCKER_HOST=")[1].splitlines()[0].strip()
                        break
                    if vm.poll() is not None:
                        raise RuntimeError("VM exited")
                    time.sleep(0.05)
                else:
                    raise RuntimeError("VM startup timed out")
                exercise(root, host, str(Path(wick).resolve()), vm.pid)
                vm.terminate()
                assert vm.wait(timeout=15) == 0 and "VM resources released" in log.read_text()
                assert not list(Path(stage).glob("wick-base*"))
            except BaseException:
                vm.kill()
                vm.wait()
                print(log.read_text(errors="replace")[-900:], file=sys.stderr)
                raise


if __name__ == "__main__":
    main(*sys.argv[1:])
