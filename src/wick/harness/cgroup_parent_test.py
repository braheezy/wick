"""Check cgroup parent wire parity, managed-pool placement and BuildKit RUN."""
import argparse
import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import tempfile
import threading

CONTAINER_ID = "a" * 64


def create_options(wick, env, requests):
    """Compare Docker v29.10.2 cli/command/container/opts.go over the same socket."""
    flags = [
        "--cpu-period=100000", "--cpu-quota=50000", "-c", "512", "--cpuset-cpus=0",
        "--memory=32m", "--memory-swap=64m", "--memory-reservation=8m",
        "--memory-swappiness=0", "--oom-score-adj=123", "--shm-size=16m",
        "--group-add=100", "--group-add", "staff", "--init", "--domainname=example.org",
        "--cgroupns=private", "--userns=host", "--ipc=private",
        "--security-opt=no-new-privileges", "--device=/dev/null:/dev/null:rwm",
        "--device-cgroup-rule=c 1:3 rwm", "--sysctl=net.ipv4.ip_unprivileged_port_start=80",
        "--log-driver=json-file", "--log-opt=max-size=8m", "--log-opt=max-file=2",
        "--storage-opt=size=16m", "--ulimit=nofile=512", "--ulimit=nofile=1024:2048",
        "--tmpfs=/tmp:size=4m,mode=1777", "--tmpfs=/cache:size=2m",
        "--link=db:database", "--cap-add=SYS_NICE", "--cap-drop=NET_RAW", "--blkio-weight=200",
    ]
    fields = """CpuPeriod CpuQuota CpuShares CpusetCpus Memory MemorySwap MemoryReservation
        MemorySwappiness OomScoreAdj ShmSize GroupAdd Init CgroupnsMode UsernsMode IpcMode
        SecurityOpt Devices DeviceCgroupRules Sysctls LogConfig StorageOpt Ulimits
        Tmpfs Links CapAdd CapDrop BlkioWeight""".split()

    def capture(client, command, options):
        before = len(requests)
        result = subprocess.run([client, *command, "--pull=never", *options, "alpine",
                                 "echo", "--init=false"], env=env, capture_output=True,
                                text=True, timeout=15)
        assert result.returncode == 0 and len(requests) == before + 1, result
        assert requests[-1]["Cmd"] == ["echo", "--init=false"]
        return requests[-1]

    for command in (("create",), ("container", "create"), ("run", "-d"), ("container", "run", "-d")):
        topic = [arg for arg in command if arg != "-d"]
        help_text = subprocess.check_output([wick, *topic, "--help"], env=env, text=True)
        assert "-c, --cpu-shares" in help_text and "--umask" in help_text, help_text
        assert "--uts " not in help_text
        reference = capture("docker", command, flags)
        actual = capture(wick, command, flags)
        assert actual["Domainname"] == reference["Domainname"] == "example.org"
        for key in fields:
            left, right = reference["HostConfig"][key], actual["HostConfig"][key]
            assert left == right, (command, key, left, right)
        host = capture(wick, command, ["--init=false", "--umask=0027", "--memory-swap=-1"])["HostConfig"]
        assert host["Init"] is False and host["Umask"] == 0o27 and host["MemorySwap"] == -1
        for invalid in (["--cpus=0.5", "--cpu-period=100000"], ["--umask=888"],
                        ["--device=/dev/mem"], ["--security-opt=seccomp=unconfined"],
                        ["--tmpfs=/proc"], ["--tmpfs=/tmp:size=1g"], ["--ipc=host"], ["--shm-size=1g"], ["--sysctl=kernel.hostname=bad"],
                        ["--storage-opt=size=1g"], ["--memory=32m", "--memory-swap=8m"],
                        ["--ulimit=nofile=80:40"], ["--init", "--pids-limit=1"]):
            before = len(requests)
            result = subprocess.run([wick, *command, *invalid, "alpine"], env=env,
                                    capture_output=True, timeout=15)
            assert result.returncode != 0 and len(requests) == before, invalid


def socket_fixture(wick, home):
    requests = []

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def reply(self, status, payload=None):
            data = json.dumps(payload).encode() if payload is not None else b""
            self.send_response(status)
            self.send_header("API-Version", "1.52")
            self.send_header("Ostype", "linux")
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            if data:
                self.wfile.write(data)

        def do_HEAD(self):
            self.reply(200)

        def do_POST(self):
            if "/wait?" in self.path:
                self.reply(200, {"StatusCode": 0})
                return
            if self.path.endswith("/start"):
                self.reply(204)
                return
            assert self.path.endswith("/containers/create"), self.path
            requests.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
            self.reply(201, {"Id": CONTAINER_ID, "Warnings": []})

        def log_message(self, *_):
            pass

    socket_path = str(home / "sock")
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{socket_path}")
    with socketserver.UnixStreamServer(socket_path, Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            create_options(wick, env, requests)
            for client in (wick, "docker"):
                for command in (("container", "create"), ("create",),
                                ("container", "run", "-d"), ("run", "-d")):
                    for flags, expected in (
                        ((), ""),
                        (("--cgroup-parent", "team"), "team"),
                        (("--cgroup-parent=team", "--cgroup-parent=/ci/build"), "/ci/build"),
                        (("--cgroup-parent=team", "--cgroup-parent="), ""),
                    ):
                        before = len(requests)
                        result = subprocess.run(
                            [client, *command, "--pull=never", "--memory=32m", "--cpus=0.5",
                             "--pids-limit=12", *flags, "alpine", "echo", "--cgroup-parent=guest"], env=env, capture_output=True, text=True,
                            timeout=15)
                        assert result.returncode == 0 and result.stdout.strip() == CONTAINER_ID, result
                        assert len(requests) == before + 1
                        host = requests[-1]["HostConfig"]
                        assert host.get("CgroupParent", "") == expected
                        assert host["Memory"] == 32 << 20
                        assert host["NanoCpus"] == 500_000_000
                        assert host["PidsLimit"] == 12
                        assert requests[-1]["Cmd"] == ["echo", "--cgroup-parent=guest"]
            before = len(requests)
            for command in (("container", "create"), ("create",),
                            ("container", "run", "-d"), ("run", "-d")):
                for flags in (("--cgroup-parent",), ("--cgroup-parent=../escape", "alpine"),
                              ("--cgroup-parent=team/work-2", "alpine")):
                    result = subprocess.run([wick, *command, *flags], env=env,
                                            capture_output=True, timeout=15)
                    assert result.returncode != 0 and len(requests) == before, result
        finally:
            server.shutdown()
            thread.join()
    print("Verified Docker create/run resources, isolation, logging and cgroup parent requests")


def live_engine(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args, client=(wick,)):
        return subprocess.check_output([*client, *args], cwd=home, env=env, text=True,
                                       timeout=120).strip()

    def inspect(container):
        return json.loads(run("inspect", container))[0]

    def placement(container, prefix):
        group = run("exec", container, "cat", "/proc/self/cgroup")
        assert group.startswith(f"0::{prefix}/work"), group
        assert run("exec", container, "cat", "/proc/1/cgroup") == group
        return group

    try:
        run("pull", "alpine")
        docker = ("docker", "-H", run("engine", "socket"))
        containers = []
        for client, parent in (((wick,), "/ci/build"), (docker, "ci/build")):
            container = run("container", "create", "--cgroup-parent", parent,
                            "--memory=32m", "--pids-limit=12", "--cpus=0.5",
                            "alpine", "sleep", "120", client=client)
            info = inspect(container)
            assert info["State"]["Status"] == "created", info
            assert info["HostConfig"]["CgroupParent"] == parent, info
            run("start", container)
            containers.append((container, parent, placement(container, "/ci/build")))
        first, second = containers
        assert first[2] != second[2], containers
        run("pause", first[0])
        assert inspect(first[0])["State"]["Status"] == "paused"
        assert placement(second[0], "/ci/build") == second[2]
        run("unpause", first[0])
        run("stats", "--no-stream", first[0])
        run("restart", "-t", "0", first[0])
        assert placement(first[0], "/ci/build") == first[2]
        assert inspect(first[0])["HostConfig"]["CgroupParent"] == first[1]
        run("stop", "-t", "0", first[0])
        info = inspect(first[0])
        assert info["State"]["Status"] == "exited", info
        assert info["HostConfig"]["CgroupParent"] == first[1], info
        run("start", first[0])
        assert placement(first[0], "/ci/build") == first[2]
        run("rm", "-f", first[0])
        assert placement(second[0], "/ci/build") == second[2]
        failed = run("create", "--cgroup-parent=/ci/build", "alpine", "/missing-command")
        run("start", failed)
        assert run("wait", failed) == "127"
        run("rm", failed)
        assert placement(second[0], "/ci/build") == second[2]
        run("rm", "-f", second[0])
        # Reusing the shared parent and slots must create clean leaf cgroups.
        for parent, prefix in (("/ci/build", "/ci/build"), ("/", ""), ("", "")):
            container = run("create", f"--cgroup-parent={parent}", "alpine", "sleep", "120")
            run("start", container)
            placement(container, prefix)
            assert inspect(container)["HostConfig"]["CgroupParent"] == parent
            run("rm", "-f", container)
        for parent in ("../escape", "ci/work-2", "ci//build"):
            result = subprocess.run([*docker, "create", f"--cgroup-parent={parent}", "alpine"],
                                    cwd=home, env=env, capture_output=True, timeout=30)
            assert result.returncode != 0, result
        assert not run("ps", "-aq")
        for client in ((wick,), docker):
            for command in (("run",), ("container", "run")):
                group = run(*command, "--rm", "--cgroup-parent=/ci/run",
                            "alpine", "cat", "/proc/self/cgroup", client=client)
                assert group.startswith("0::/ci/run/work"), group
                container = run(*command, "-d", "--cgroup-parent=ci/run",
                                "alpine", "sleep", "120", client=client)
                placement(container, "/ci/run")
                run("rm", "-f", container)
        compose = ("compose", "-p", "cgcheck")
        (home / "compose.yaml").write_text("""services:
  app:
    image: alpine
    command: [sleep, "120"]
    cgroup_parent: /ci/app
    cpu_period: 75001
    cpu_quota: 12345
  peer:
    image: alpine
    command: [sleep, "120"]
""")
        app = "cgcheck-app-1"
        run(*compose, "up", "-d")
        resources = inspect(app)["HostConfig"]
        assert resources["CgroupParent"] == "/ci/app"
        assert resources["CpuPeriod"] == 75001 and resources["CpuQuota"] == 12345
        assert resources["NanoCpus"] == 0
        first = inspect(app)["Id"]
        peer = inspect("cgcheck-peer-1")["Id"]
        placement(app, "/ci/app")
        run(*compose, "up", "-d")
        assert inspect(app)["Id"] == first
        (home / "compose.override.yaml").write_text(
            "services: {app: {cgroup_parent: ../escape}}")
        invalid = subprocess.run([wick, *compose, "up", "-d"], cwd=home, env=env,
                                 capture_output=True, timeout=30)
        assert invalid.returncode != 0, invalid
        assert inspect(app)["Id"] == first
        (home / "compose.override.yaml").unlink()
        group = run(*compose, "run", "--rm", "app", "cat", "/proc/self/cgroup")
        assert group.startswith("0::/ci/app/work"), group
        (home / "compose.override.yaml").write_text(
            "services: {app: {cgroup_parent: /ci/changed}}")
        run(*compose, "up", "-d")
        assert inspect(app)["Id"] != first
        assert inspect("cgcheck-peer-1")["Id"] == peer
        placement(app, "/ci/changed")
        changed = inspect(app)["Id"]
        (home / "compose.override.yaml").write_text(
            'services: {app: {cgroup_parent: ""}}')
        run(*compose, "up", "-d")
        assert inspect(app)["Id"] != changed
        assert inspect("cgcheck-peer-1")["Id"] == peer
        assert inspect(app)["HostConfig"]["CgroupParent"] == ""
        placement(app, "")
        run(*compose, "down")
        assert not run("ps", "-aq")
    finally:
        run("engine", "stop")
    print("Verified custom cgroup placement, sibling isolation, lifecycle and cleanup")


def build_engine(wick, home):
    env = dict(HOME=str(home), PATH=os.environ["PATH"])

    def run(*args):
        return subprocess.check_output([wick, *args], cwd=home, env=env,
                                       text=True, timeout=180).strip()

    (home / "Dockerfile").write_text(
        "FROM alpine\nRUN cat /proc/self/cgroup > /build-cgroup\n")
    try:
        for command in (("build",), ("image", "build"), ("builder", "build"),
                        ("buildx", "build"), ("buildx", "b")):
            run(*command, "--no-cache", "--load", "-t", "cgbuild:probe",
                "--cgroup-parent=ignored", "--cgroup-parent=/ci/build", ".")
            group = run("run", "--rm", "cgbuild:probe", "cat", "/build-cgroup")
            assert group.startswith("0::"), group
        run("build", "--no-cache", "-t", "cgbuild:probe",
            "--cgroup-parent=/ci/build", "--cgroup-parent=", ".")
        group = run("run", "--rm", "cgbuild:probe", "cat", "/build-cgroup")
        assert group.startswith("0::"), group
    finally:
        run("engine", "stop")
    print("Verified build aliases and RUN output with explicit and default parents")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--live", action="store_true")
    mode.add_argument("--build", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise = build_engine if args.build else live_engine if args.live else socket_fixture
        exercise(args.wick.resolve(), Path(directory))
