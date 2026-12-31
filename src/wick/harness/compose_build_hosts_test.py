"""Verify Compose build hosts and limits inside an offline managed BuildKit RUN."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(client, archive, home):
    context = home / "context"
    context.mkdir()
    state = home / ".wick"
    state.mkdir(mode=0o700)
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args):
        return subprocess.run([client, *args], env=env, cwd=context, text=True,
                              stdout=subprocess.PIPE, timeout=120, check=True).stdout

    (context / "check.go").write_text(r'''package main
import ("os"; "strings"; "syscall"; "fmt")
func main() {
    var shm syscall.Statfs_t
    if err := syscall.Statfs("/dev/shm", &shm); err != nil { panic(err) }
    if shm.Blocks * uint64(shm.Bsize) != 8 << 20 { panic(fmt.Sprint("shm blocks: ", shm.Blocks)) }
    var limit syscall.Rlimit
    if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit); err != nil { panic(err) }
    if limit.Cur != 512 || limit.Max != 512 { panic(fmt.Sprint("nofile: ", limit)) }
    data, err := os.ReadFile("/etc/hosts")
    if err != nil { panic(err) }
    missing := map[string]bool{"10.73.0.1 gateway":true, "192.0.2.20 mirror":true, "192.0.2.10 mirror":true, "::1 mirror":true}
    for _, line := range strings.Split(string(data), "\n") {
        delete(missing, strings.Join(strings.Fields(line), " "))
    }
    if len(missing) != 0 { panic(string(data)) }
}
''')
    subprocess.run(["go", "build", "-o", "check", "check.go"], cwd=context,
                   env=dict(os.environ, GOOS="linux", GOARCH="arm64", CGO_ENABLED="0", GOPROXY="off"),
                   check=True, timeout=120)
    (context / "Dockerfile").write_text('FROM scratch\nCOPY check /check\nRUN ["/check"]\n')
    (context / "compose.yaml").write_text("""name: hostcheck
services:
  app:
    build:
      context: .
      shm_size: 8e0MiB
      ulimits: {nofile: 512}
      extra_hosts:
        gateway: host-gateway
        mirror: [192.0.2.20, 192.0.2.10, "::1"]
""")
    target = json.loads(run("compose", "build", "--print"))["target"]["app"]
    assert target["shm-size"] == "8388608" and target["ulimits"] == ["nofile=512"], target
    assert target["extra-hosts"] == {"gateway": "host-gateway", "mirror": "192.0.2.20,192.0.2.10,::1"}
    run("engine", "provision", state / "cache.ext4", "--archive", archive, "--gib", "1")
    try:
        run("compose", "build", "--no-cache", "app")
    finally:
        run("engine", "stop")
    print("Verified shm size, file limits, gateway and multiple addresses inside a managed BuildKit RUN")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(tmp))
