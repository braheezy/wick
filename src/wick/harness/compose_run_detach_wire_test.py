"""Exercise the detached CLI against a disposable Engine API socket without a VM."""
import http.server
import json
import os
from pathlib import Path
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading

wick = Path(sys.argv[1]).resolve()
container_id = "a" * 64


class Engine(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def reply(self, status, value=None):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.server.requests.append(("GET", self.path))
        self.reply(200, dict(capacity=32, project_sources=True, restart_policies=True, containers=self.server.containers, images=[dict(name="busybox:1.37", digest="sha256:" + "b" * 64)] * (2 if self.server.group is not None else 1),
                             service_gateway=True, service_links=True, scoped_aliases=True, named_networks=True, multi_bridge=True, multi_ipam=True, ipv4_ipam=True,
                             network_interfaces=True, link_local_ips=True, volumes=getattr(self.server, "volumes", False), publish=True, multiple_ports=True, port_hints=getattr(self.server, "port_hints", False), export_path=None, writable=False))

    def do_POST(self):
        self.server.requests.append(("POST", self.path))
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path.startswith("/v1.52/containers/create?"):
            self.server.create = json.loads(body)
            if self.server.group is not None:
                token = "abc"[len(self.server.group)] * 64
                self.server.group[token] = self.server.create
                self.reply(201, {"Id": token})
            else:
                self.reply(201, {"Id": container_id})
        elif self.server.group is not None and self.path.endswith("/start"):
            assert self.path.split("/")[-2] in self.server.group
            self.reply(204)
        elif self.path == f"/v1.52/containers/{container_id}/start":
            self.reply(500 if self.server.fail_start else 204)
        elif self.path.startswith("/v1.52/containers/") and "/stop?t=" in self.path:
            self.reply(self.server.stop_status)
        else:
            self.reply(400)

    def do_DELETE(self):
        self.server.requests.append(("DELETE", self.path))
        self.reply(self.server.delete_status)


with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    path = Path(home, "engine.sock")
    Path(home, "compose.yaml").write_text("services: {app: {image: busybox:1.37, environment: {PROJECT: '$FROM_PROJECT'}, network_mode: none, stop_grace_period: 4s, restart: any, healthcheck: {test: [CMD, echo], interval: 2s}}}\n")
    env = dict(HOME=home, PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{path}")
    with socketserver.UnixStreamServer(str(path), Engine) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            server.group = None
            server.containers = []
            server.stop_status = 204
            server.delete_status = 204
            Path(home, "command.env").write_text('ARRAY[1]="\\0123-$WHO" SPACE="one two"\n变量=value\nWHO=file\n')
            Path(home, "first.env").write_text("FROM_PROJECT=first\n")
            Path(home, "last.env").write_text("FROM_PROJECT=last\n")
            run_env = dict(env, COMPOSE_DISABLE_ENV_FILE="true", COMPOSE_ENV_FILES=",first.env,,last.env,")
            for options, remove, failed in ((["--detach"], False, False),
                                            (["-d", "--rm"], True, False),
                                            (["--dry-run=false", "-d", "--entrypoint", r"echo a\tb $(literal words) 2>file"], False, False),
                                            (["-d"], False, True)):
                server.requests = []
                server.create = None
                server.fail_start = failed
                result = subprocess.run([wick, "compose", "-p", "wire", "run", *options, "--env-from-file", "command.env", "-e", "WHO=cli",
                                         "app", "echo", "--detach"], cwd=home, env=run_env,
                                        text=True, capture_output=True, timeout=10)
                assert bool(result.returncode) == failed, result
                assert result.stdout == ("" if failed else container_id + "\n"), result
                assert server.create["HostConfig"].get("AutoRemove", False) == remove
                assert "RestartPolicy" not in server.create["HostConfig"]
                assert server.create["Healthcheck"]["Test"] == ["CMD", "echo"]
                assert server.create["Healthcheck"]["Interval"] == 2000000000
                assert server.create["Env"] == ["ARRAY[1]=S-cli", "PROJECT=last", "SPACE=one two", "WHO=cli", "变量=value"], server.create
                assert server.create["Cmd"] == ["echo", "--detach"]
                if "--entrypoint" in options:
                    assert server.create["Entrypoint"] == ["echo", "a\tb", "$(literal words)"], server.create
                assert server.create["WickProjectSource"] == dict(directory=home, files=f"{home}/compose.yaml")
                assert server.create["WickCompose"]["service"].startswith("run-")
                assert server.create["WickCompose"]["one_off_service"] == "app"
                create = server.requests[1]
                assert create[0] == "POST" and create[1].startswith("/v1.52/containers/create?name=wire-run-")
                expected = [("GET", "/v1.52/wick/compose/v1?images=busybox:1.37"), create,
                            ("POST", f"/v1.52/containers/{container_id}/start")]
                if failed:
                    expected.append(("DELETE", f"/v1.52/containers/{container_id}?force=1"))
                assert server.requests == expected, server.requests
            server.fail_start = False

            Path(home, "addresses.yaml").write_text("""
services:
  app:
    image: busybox:1.37
    networks:
      cache: {gw_priority: -3, ipv4_address: 172.28.0.7, mac_address: "02:42:ac:11:00:07", aliases: [worker]}
      storage: {gw_priority: 7, ipv4_address: 172.29.0.8, link_local_ips: [169.254.5.6]}
networks:
  cache: {ipam: {config: [{subnet: 172.28.0.0/24}]}}
  storage: {ipam: {config: [{subnet: 172.29.0.0/24}]}}
""")
            for options in ([], ["--use-aliases"]):
                result = subprocess.run([wick, "compose", "-p", "wire", "-f", "addresses.yaml",
                                         "run", "-d", *options, "app", "true"], cwd=home, env=env,
                                        text=True, capture_output=True, timeout=10)
                assert result.returncode == 0, result
                spec = server.create
                assert spec["WickGatewayLane"] == 1, spec
                assert spec["WickGatewayPriorities"] == [-3, 7] + [0] * 6, spec
                cache, storage, *_ = spec["WickCompose"]["allocations"]
                assert (cache["ip"], storage["ip"]) == (0xac1c0007, 0xac1d0008), spec
                assert spec["WickMacAddresses"][0] == "02:42:ac:11:00:07", spec
                assert spec["WickLinkLocal"]["lane"] == 1, spec
                assert spec["WickLinkLocal"]["ips"][0] == 0xa9fe0506, spec
                assert bool(spec.get("WickNetworkAliases")) == bool(options), spec

            server.volumes = True
            for flag, mode, readonly in [("-v", "rw,nocopy,ro", True), ("--volume", "ro,rw", False)]:
                result = subprocess.run([wick, "compose", "-p", "wire", "run", "-d", flag,
                                         f"cache:/data:{mode}", "app", "true"], cwd=home, env=run_env,
                                        text=True, capture_output=True, timeout=10)
                assert result.returncode == 0, result
                mount, = server.create["HostConfig"]["Mounts"]
                assert mount["Source"] == "cache" and mount["Target"] == "/data", mount
                assert mount.get("ReadOnly", False) == readonly, mount
                assert (mount.get("VolumeOptions") or {}).get("NoCopy", False) == ("nocopy" in mode), mount
            server.volumes = False

            Path(home, "ports.yaml").write_text("services: {app: {image: busybox:1.37, ports: [80]}}")
            for flags, expected in [
                    (["--publish=127.0.0.1:00:+81"], {"81/tcp": [{"HostIp": "127.0.0.1", "HostPort": ""}]}),
                    (["-P"], {"80/tcp": [{"HostIp": "0.0.0.0", "HostPort": ""}]}),
                    (["-p127.0.0.1::81", "--publish=127.0.0.1:41000-41008:53/udp"],
                     {"81/tcp": [{"HostIp": "127.0.0.1", "HostPort": ""}],
                      "53/udp": [{"HostIp": "127.0.0.1", "HostPort": "41000-41008"}]})]:
                result = subprocess.run([wick, "compose", "-p", "wire", "-f", "ports.yaml",
                                         "run", "-d", *flags, "app"], cwd=home, env=env,
                                        text=True, capture_output=True, timeout=10)
                assert result.returncode == 0, result
                assert server.create["HostConfig"]["PortBindings"] == expected, server.create
                assert "WickPortHints" not in server.create

            # A fully occupied range must fail before ContainerCreate.
            with socket.socket() as left, socket.socket() as right:
                left.bind(("127.0.0.1", 0))
                left.listen()
                port = left.getsockname()[1]
                for adjacent in (port - 1, port + 1):
                    if adjacent > 65535:
                        continue
                    try:
                        right.bind(("127.0.0.1", adjacent))
                        break
                    except OSError:
                        continue
                else:
                    raise AssertionError("no neighboring loopback port for test")
                right.listen()
                first = min(port, adjacent)
                server.requests = []
                blocked = subprocess.run([wick, "compose", "-p", "wire", "-f", "ports.yaml",
                                          "run", "-d", "-p", f"127.0.0.1:{first}-{first+1}:80", "app"],
                                         cwd=home, env=env, text=True, capture_output=True, timeout=10)
                assert blocked.returncode and "already in use" in blocked.stderr, blocked
                assert [method for method, _ in server.requests] == ["GET"], server.requests

            server.port_hints = True
            # A wide range declared first must leave the low port for the
            # narrow interval. The fixed binding takes its other candidate.
            for protocol, kind in (("tcp", socket.SOCK_STREAM), ("udp", socket.SOCK_DGRAM)):
                for low in range(32000, 32100, 3):
                    with socket.socket(type=kind) as a, socket.socket(type=kind) as b, socket.socket(type=kind) as c:
                        try:
                            for offset, probe in enumerate((a, b, c)):
                                probe.bind(("127.0.0.1", low + offset))
                        except OSError:
                            continue
                        break
                else:
                    raise AssertionError("no free loopback port triple")
                spans = [f"{low}-{low+2}", f"{low}-{low+1}", str(low+1)]
                flags = [f"-p127.0.0.1:{span}:{80+i}/{protocol}" for i, span in enumerate(spans)]
                result = subprocess.run([wick, "compose", "-p", "wire", "-f", "ports.yaml",
                                         "run", "-d", *flags, "app"], cwd=home, env=env,
                                        text=True, capture_output=True, timeout=10)
                assert result.returncode == 0, result
                assert server.create["HostConfig"]["PortBindings"] == {
                    f"{80+i}/{protocol}": [{"HostIp": "127.0.0.1", "HostPort": span}]
                    for i, span in enumerate(spans)}, server.create
                assert server.create["WickPortHints"] == [low+2, low] + [0]*6, server.create

                # The dependency starts first. Its broad range must leave
                # both low ports for the two dependent replicas.
                Path(home, "group.yml").write_text(f"""
services:
  gateway:
    image: busybox:1.37
    ports: ["127.0.0.1:{low}-{low+2}:80/{protocol}"]
  app:
    image: busybox:1.37
    depends_on: [gateway]
    scale: 2
    ports: ["127.0.0.1:{low}-{low+1}:81/{protocol}"]
""")
                server.group = {}
                result = subprocess.run([wick, "compose", "-p", "wire", "-f", "group.yml",
                                         "--parallel", "1", "up", "-d"], cwd=home, env=env,
                                        text=True, capture_output=True, timeout=10)
                assert result.returncode == 0, result
                creates = list(server.group.values())
                assert [spec["WickPortHints"][0] for spec in creates] == [low+2, low, low+1], creates
                assert creates[1]["WickCompose"]["hash"] == creates[2]["WickCompose"]["hash"]
                server.group = None

            Path(home, "base.yml").write_text("""
jobs:
  base:
    image: busybox:1.37
    network_mode: none
    command: echo inherited
    triggers: {manual: true}
""")
            Path(home, "jobs.yml").write_text("""
jobs:
  archive:
    extends: {file: base.yml, service: base}
    profiles: [maintenance]
    triggers: {manual: true}
  timer:
    image: busybox:1.37
    triggers: {manual: false, schedule: ["0 * * * *"]}
""")
            for name in ("timer", "archive"):
                server.requests = []
                result = subprocess.run([wick, "compose", "-p", "wire", "-f", "jobs.yml", "run", "-d", name],
                                        cwd=home, env=env, text=True, capture_output=True, timeout=10)
                if name == "timer":
                    assert result.returncode and "manual job disabled" in result.stderr, result
                    assert not server.requests, server.requests
                    continue
                assert result.returncode == 0 and result.stdout == container_id + "\n", result
                assert server.create["Cmd"] == ["echo", "inherited"]
                assert server.create["WickCompose"]["one_off_service"] == name
                assert server.requests[-1] == ("POST", f"/v1.52/containers/{container_id}/start")

            def record(service, identity, state="running", project="wire", one_off=None):
                owner = dict(project=project, service=service, number=1, hash="b" * 64)
                if one_off:
                    owner["one_off_service"] = one_off
                return dict(id=identity * 64, name=f"{project}-{service}-1", state=state,
                            owner=owner, digest="sha256:" + "b" * 64, private=False,
                            published=False, bound=False)

            server.containers = [record("app", "c"), record("app", "d", project="other"),
                                 record("run-live", "f", one_off="app")]
            result = subprocess.run([wick, "compose", "-p", "wire", "-f", "ports.yaml",
                                     "run", "-d", "app"], cwd=home, env=env,
                                    text=True, capture_output=True, timeout=10)
            assert result.returncode == 0, result
            assert server.create["HostConfig"]["Links"] == [
                "wire-app-1:app", "wire-app-1:app-1", "wire-app-1:wire-app-1"], server.create

            server.containers = [
                record("old", "c"), record("done", "d", "exited"),
                record("old", "e", project="other"),
                record("run-live", "f", one_off="app"),
                record("run-done", "1", "exited", one_off="app"),
            ]
            route = "/v1.52/containers/"
            cleanup = [("POST", route + "c" * 64 + "/stop?t=10"),
                       ("DELETE", route + "c" * 64), ("DELETE", route + "d" * 64),
                       ("DELETE", route + "1" * 64)]
            for args in (["run", "-d", "--no-deps", "--remove-orphans", "app"],
                         ["up", "-d", "--remove-orphans", "app"],
                         ["down", "--remove-orphans", "app"],
                         ["run", "-d", "--no-deps", "--remove-orphans=false", "app"],
                         ["up", "-d", "--remove-orphans=false", "app"],
                         ["down", "--remove-orphans=false", "app"]):
                server.requests = []
                result = subprocess.run([wick, "compose", "-p", "wire", *args],
                                        cwd=home, env=env, capture_output=True, timeout=10)
                assert result.returncode == 0, (args, result)
                calls = server.requests[1:]
                enabled = "--remove-orphans" in args
                if args[0] == "down":
                    expected = [
                        ("POST", route + "f" * 64 + "/stop?t=4"),
                        ("DELETE", route + "f" * 64), cleanup[-1]] + cleanup[:-1]
                    assert calls == (expected if enabled else []), calls
                else:
                    policy = server.create["HostConfig"].get("RestartPolicy")
                    assert policy == (dict(Name="always", MaximumRetryCount=0) if args[0] == "up" else None), policy
                    assert server.create["Healthcheck"]["Test"] == ["CMD", "echo"]
                    expected = cleanup if enabled else []
                    assert calls[:len(expected)] == expected, calls
                    create, start = calls[len(expected):]
                    assert create[0] == "POST" and create[1].startswith(route + "create?name=")
                    assert start == ("POST", route + container_id + "/start"), calls
            server.stop_status = 304
            server.delete_status = 404
            server.requests = []
            result = subprocess.run([wick, "compose", "-p", "wire", "run", "-d",
                                     "--remove-orphans", "app"], cwd=home, env=env,
                                    capture_output=True, timeout=10)
            assert result.returncode == 0 and server.requests[1:5] == cleanup, result
            server.stop_status = 409
            server.requests = []
            result = subprocess.run([wick, "compose", "-p", "wire", "run", "-d",
                                     "--remove-orphans", "app"], cwd=home, env=env,
                                    capture_output=True, timeout=10)
            assert result.returncode != 0 and server.requests[1:] == cleanup[:1], result
        finally:
            server.shutdown()
            worker.join()
    print("Verified detached startup, failed-start cleanup and orphan mutations for up, run and down")
