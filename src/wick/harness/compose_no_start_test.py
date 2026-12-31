"""Compose 5.8.1 create-only startup and attach dry-run on a disposable socket."""
import ipaddress
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import IDENTITY, IMAGE, reply, request, snapshot


def hook(listener, word, code):
    token = "d" * 64
    conn, body = request(listener, "POST", f"/v1.52/containers/{IDENTITY}/exec")
    spec = json.loads(body)
    assert spec["Cmd"] == ["echo", word] and not spec["AttachStdin"], spec
    if word == "ready":
        assert spec["User"] == "1000" and spec["WorkingDir"] == "/tmp" and spec["Env"] == ["A=B"], spec
    reply(conn, "201 Created", json.dumps({"Id": token}).encode())
    conn, _ = request(listener, "POST", f"/v1.52/exec/{token}/start")
    with conn:
        conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
    conn, _ = request(listener, "GET", f"/v1.52/exec/{token}/json")
    reply(conn, "200 OK", json.dumps({"Running": False, "ExitCode": code}).encode())


def exercise(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    for grant in ("security_opt: [seccomp=unconfined]", "user: '0:0'", "cap_add: [SYS_ADMIN]",
                  "devices: ['/dev/dri:/dev/gpu:rw']", "ipc: host", "sysctls: {kernel.shmmax: 1234}",
                  "sysctls: [net.ipv4.ip_local_port_range=30000 20000]",
                  "sysctls: {net.ipv4.tcp_syn_retries: 128}",
                  "sysctls: {net.ipv4.ip_local_port_range: '2000 3000', net.ipv4.ip_unprivileged_port_start: 2001}"):
        (home / "compose.yaml").write_text(f"services: {{web: {{image: {IMAGE}, {grant}}}}}\n")
        cli = [binary, "compose", "-p", "demo"]
        subprocess.run([*cli, "config", "-q"], cwd=home, env=env, check=True, timeout=5)
        for args in (("create",), ("up", "-d"), ("run", "--rm", "web", "true")):
            rejected = subprocess.run([*cli, *args], cwd=home, env=env, capture_output=True, timeout=5)
            assert rejected.returncode == 1 and b"services.web." in rejected.stderr, rejected
            assert not select.select([listener], [], [], 0)[0]
    for kind in ("config", "secret"):
        (home / "compose.yaml").write_text(
            f"services: {{web: {{image: {IMAGE}, {kind}s: [shared]}}}}\n"
            f"{kind}s: {{shared: {{external: true, file: missing}}}}\n")
        rejected = subprocess.run([binary, "compose", "-p", "demo", "create"], cwd=home,
                                  env=env, capture_output=True, timeout=5)
        assert rejected.returncode and f"external {kind}".encode() in rejected.stderr, rejected
        assert not select.select([listener], [], [], 0)[0]
    (home / "compose.yaml").write_text(f"services: {{web: {{image: {IMAGE}}}}}\n")
    state = snapshot()
    record = state["containers"].pop()

    def invoke(*args, create=False, start=False, error=None, config=None, phase=None):
        command = [binary, "compose", "-p", "demo", "--progress=plain", *args]
        with subprocess.Popen(command, env=env, cwd=home, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
                data = dict(state, images=[]) if "attach" in args else state
                reply(conn, "200 OK", json.dumps(data).encode())
                if create:
                    name = "demo_web_1" if "--compatibility" in args else "demo-web-1"
                    if state.get("scoped_aliases"):
                        name = "demo-web_api.dev-1"
                    conn, body = request(listener, "POST", f"/v1.52/containers/create?name={name}")
                    if state.get("project_sources"):
                        source = json.loads(body)["WickProjectSource"]
                        assert source == dict(directory=str(home.resolve()),
                                              files=f"{home.resolve()}/compose.yaml,{home.resolve()}/extra.yml"), source
                    if state.get("scoped_aliases"):
                        payload = json.loads(body)
                        assert payload["HostConfig"]["RestartPolicy"] == dict(Name="always", MaximumRetryCount=0)
                        assert payload["WickDisableServiceAlias"], payload
                        assert payload["WickNetworkAliases"] == ["01:back_end", "both", "02:front.internal", "01:web_api.dev"], payload
                        assert payload["WickCompose"]["internal"] == 2, payload
                        assert payload["WickCompose"]["attachable"] == 2, payload
                        assert payload["WickCompose"]["membership"] == 3, payload
                        assert payload["WickBindingDefaults"] == [None, "loopback"] + [None] * 6
                        storage_labels, cache_labels, *other = payload["WickNetworkLabels"]
                        assert storage_labels["com.docker.compose.network"] == "storage" and not any(other)
                        assert cache_labels == {"com.docker.compose.network": "cache", "com.docker.compose.version": "5.8.1",
                                                "com.docker.compose.project": "demo", "tier": "private", "audit": ""}
                        storage, cache, *unused = payload["WickCompose"]["allocations"]
                        assert storage["ip"] == int(ipaddress.IPv4Address("172.29.0.7")), storage
                        assert cache["ip"] == 0 and cache["pool"]["gateway"] == int(ipaddress.IPv4Address("172.28.0.9")), cache
                        assert not any(unused), unused
                    if state.get("ipv4_ranges"):
                        payload = json.loads(body)
                        aux, *unused = payload["WickAuxAddresses"]
                        assert aux == dict(router="172.28.0.65", gateway2="172.28.0.64") and not any(unused)
                        assert payload["WickLinkLocal"] == {
                            "lane": 0, "ips": [int(ipaddress.IPv4Address(f"169.254.1.{i}")) for i in (2, 3)] + [0] * 6,
                        }, payload
                        assert payload["WickInterfaces"] == ["web0"], payload
                        assert payload["ExposedPorts"] == dict.fromkeys([
                            "80/tcp", "81/tcp", "82/tcp", "53/udp", "443/tcp", "5000/udp",
                            "99/tcp", "100/tcp", "65534/udp", "65535/udp"], {}), payload
                        assert payload["HostConfig"]["PortBindings"] == {
                            "80/tcp": [{"HostIp": "127.0.0.1", "HostPort": "8080"}],
                            "53/udp": [{"HostIp": "0.0.0.0", "HostPort": "8053"}],
                            "443/tcp": [{"HostIp": "127.0.0.1", "HostPort": ""}],
                            "5000/udp": [{"HostIp": "127.0.0.1", "HostPort": "9000-9004"}],
                            "99/tcp": [{"HostIp": "127.0.0.1", "HostPort": "9300"}],
                            "100/tcp": [{"HostIp": "127.0.0.1", "HostPort": "9301"}],
                        }, payload
                        assert payload["HostConfig"]["Dns"] == ["192.0.2.54"], payload
                        assert payload["Tty"] and payload["OpenStdin"], payload
                        assert payload["HostConfig"]["RestartPolicy"]["Name"] == "unless-stopped", payload
                        probe = payload["Healthcheck"]
                        assert probe["Test"] == ["NONE"] and probe["Retries"] == 0 and probe["Timeout"] == 2000000000, probe
                        assert payload["HostConfig"]["Links"] == ["remote:cache.dev"], payload
                        ip = int(ipaddress.IPv4Address("172.28.0.64"))
                        allocation = payload["WickCompose"]["allocation"]
                        assert allocation["dynamic"] == {"base": ip, "prefix": 26}, allocation
                        assert allocation["reserved"] == [ip, ip + 1], allocation
                        assert payload["WickDisableServiceAlias"] and payload["WickNetworkAliases"] == ["public"], payload
                    if config:
                        assert json.loads(body)["WickConfigs"] == [
                            {"target": "/embedded", "content": "key=value", "uid": 1000, "gid": 1001, "mode": 0o644},
                            {"target": "/etc/values", "content": "test-data", "uid": 0, "gid": 0, "mode": 0o440}], body
                        host = json.loads(body)["HostConfig"]
                        assert host["MemorySwap"] == 24 << 20 and host["Memory"] == 16 << 20, host
                        assert host["CpuPeriod"] == 75001 and host["CpuQuota"] == 12345, host
                        assert "NanoCpus" not in host, host
                        assert host["CpusetCpus"] == "0" and host["OomScoreAdj"] == 250, host
                        assert host["MemoryReservation"] == 8 << 20 and host["CpuShares"] == 512, host
                        assert json.loads(body)["Domainname"] == "example.test"
                        assert host["Dns"] == ["192.0.2.53"], host
                        assert host["DnsOptions"] == ["ndots:1", "rotate"], host
                        assert host["DnsSearch"] == ["svc.example.test", "."], host
                        assert host["LogConfig"] == {"Type": "local", "Config": {"max-file": "3", "max-size": "8k", "mode": "blocking", "compress": "false"}}, host
                        assert host["Init"] is True, host
                        assert host["Sysctls"] == {
                            "net.core.somaxconn": "512", "net.ipv4.tcp_keepalive_time": "60",
                            "net.ipv4.ip_local_port_range": "40000 65535",
                            "net.ipv4.ip_unprivileged_port_start": "35000",
                            "net.ipv4.tcp_tw_reuse": "2", "net.ipv4.tcp_max_syn_backlog": "2048",
                        }, host
                        assert host["GroupAdd"] == ["1000", "staff"], host
                        assert host["Umask"] == 0o27, host
                        assert host["Ulimits"] == [{"Name": "core", "Soft": 0, "Hard": 0},
                                                   {"Name": "nofile", "Soft": 4096, "Hard": 8192}], host
                        assert host["Tmpfs"] == {"/tmp": "size=4194303,mode=700", "/cache": "size=6291456,mode=750",
                                                 "/var/spool/app": "size=6291456,mode=1777"}, host
                        assert host["ShmSize"] == 8388607, host
                        assert host["StorageOpt"] == {"size": "33554431"}, host
                        mount, control = host["Mounts"]
                        assert control["Type"] == "bind" and not control["ReadOnly"], control
                        assert control["Source"] == control["Target"] == "/var/run/docker.sock", control
                        assert mount["Type"] == "bind" and mount["ReadOnly"]
                        assert mount["Source"] == str(config) and mount["Target"] == "/etc/app.ini", mount
                        assert not (mount.get("BindOptions") or {}).get("CreateMountpoint"), mount
                    record.update(name=name, owner=json.loads(body)["WickCompose"], state="created")
                    state["containers"].append(record)
                    reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
                if start:
                    conn, _ = request(listener, "POST", f"/v1.52/containers/{IDENTITY}/start")
                    reply(conn, "204 No Content")
                    record["state"] = "running"
                if phase:
                    hook(listener, phase, 23 if error else 0)
                    if phase == "bye" and not error:
                        conn, _ = request(listener, "POST", f"/v1.52/containers/{IDENTITY}/stop?t=10")
                        reply(conn, "204 No Content")
                out, err = proc.communicate(timeout=5)
                assert not select.select([listener], [], [], 0)[0], args
                if error:
                    assert proc.returncode != 0 and error in err, (args, out, err)
                else:
                    assert proc.returncode == 0, (args, out, err)
                return out
            finally:
                if proc.poll() is None:
                    proc.kill()

    project = home / "compose.yaml"
    initial = project.read_text()
    project.write_text(f"services: {{web: {{image: {IMAGE}, pull_policy: every_1h30m}}}}\n")
    image = state["images"][0]
    image["tag_age_ns"] = 5400 * 10**9
    assert json.loads(invoke("plan", "--format=json"))["pulls"] == []
    image["tag_age_ns"] += 1
    assert json.loads(invoke("plan", "--format=json"))["pulls"] == [IMAGE]
    assert invoke("up", "--dry-run", "--no-start") == f"pull {IMAGE}\nreplan after pull\n".encode()
    assert invoke("create", "--dry-run", "--pull=never") == b"create web\n"
    del image["tag_age_ns"]
    project.write_text(initial)

    assert invoke("up", "--dry-run", "--no-start", "-y") == b"create web\n"
    assert invoke("create", "--dry-run", "--scale", "web=1", "web") == b"create web\n"
    state["project_sources"] = True
    (home / "extra.yml").write_text("services: {}\n")
    invoke("-f", "compose.yaml", "-f", "./extra.yml", "create", "-y", "--no-build", "--pull=never", "web", create=True)
    del state["project_sources"]
    invoke("up", "--no-start", "--yes", "--wait")
    invoke("up", "--yes=false", "--no-start")
    assert invoke("up", "--dry-run", "--no-start=false") == b"start web\n"
    assert invoke("scale", "web=2", "--no-deps", "--dry-run", "web=1") == b"start web\n"
    invoke("scale", "web=1", start=True)
    invoke("create", "--no-recreate", "web")
    invoke("up", "-y", "--no-start")
    (home / "compose.yaml").write_text(f"""services:
  web: {{image: {IMAGE}, depends_on: [db]}}
  db: {{image: {IMAGE}}}
  other: {{image: {IMAGE}}}
""")
    state["images"].append(state["images"][0])
    grow = b"keep web\ncreate web[2]\nstart web[2]\n"
    assert invoke("scale", "--dry-run", "web=2") == b"create db\nstart db\n" + grow
    state["images"].pop()
    assert invoke("scale", "web=2", "--dry-run", "--no-deps") == grow
    assert invoke("scale", "--dry-run", "--no-deps", "web=0") == b"stop web\nremove web\n"
    for args in (("--dry-run", "attach", "web"), ("attach", "web", "--dry-run", "--no-stdin")):
        invoke(*args, error=b"dry-run mode")

    env["WICK_TEXT"] = "test-data"
    state.update(containers=[], inline_configs=True, mount_limits=True, tmpfs_targets=True, storage_size=True, task_limits=True, network_sysctls=True, process_limits=True, container_init=True, api_socket=True, log_config=True, multiple_mounts=True, resolver_settings=True, supplementary_groups=True, export_path=str(home), live_paths=True, shared_project=True)
    config = home / "app.ini"
    (home / "compose.yaml").write_text(f"""services:
  web:
    image: {IMAGE}
    post_start: [{{command: echo ready, user: "1000", working_dir: /tmp, environment: [A=B]}}]
    pre_stop: [{{command: [echo, bye]}}]
    shm_size: 8388607
    storage_opt: {{size: '33554431'}}
    init: true
    use_api_socket: true
    logging: {{driver: local, options: {{max-size: 8k, max-file: 3, mode: blocking, compress: "false"}}}}
    hostname: web
    domainname: example.test
    dns: ["", 192.0.2.53, 192.0.2.53]
    dns_search: [svc.example.test, ".", svc.example.test]
    dns_opt: ["ndots:1", rotate]
    cpuset: "0"
    oom_score_adj: 250
    mem_limit: 1.6e1MiB
    memswap_limit: 2.4e1M
    mem_reservation: "8e0 MiB"
    cpu_shares: 512.75
    cpu_period: 75001.25
    cpu_quota: 12345.9
    sysctls:
      - net.core.somaxconn=512
      - net.ipv4.tcp_keepalive_time=60
      - net.ipv4.ip_local_port_range=40000 65535
      - net.ipv4.ip_unprivileged_port_start=35000
      - net.ipv4.tcp_tw_reuse=2
      - net.ipv4.tcp_max_syn_backlog=2048
    group_add: [1000, staff]
    umask: "0027"
    ulimits: {{nofile: {{soft: 4096, hard: 8192}}, core: 0}}
    tmpfs: ["/cache:mode=0700", "/var/spool/app", "/cache:mode=0750"]
    volumes: [{{type: tmpfs, target: /scratch/../tmp//, tmpfs: {{size: 4194303, mode: 0700}}}}]
    configs: [{{source: settings, target: /etc/app.ini}}, {{source: embedded, uid: "1000", gid: "1001", mode: 420}}, {{source: fromenv, target: /etc/values, mode: "440"}}]
configs: {{settings: {{file: app.ini}}, embedded: {{content: "key=value"}}, fromenv: {{environment: WICK_TEXT}}}}
""")
    missing = subprocess.run([binary, "compose", "-p", "demo", "create"], cwd=home,
                             env=env, capture_output=True, timeout=3)
    assert missing.returncode and not config.exists() and not select.select([listener], [], [], 0)[0], missing
    config.write_text("hello")
    invoke("--compatibility", "create", "web", create=True, config=config)
    invoke("start", "web", start=True, phase="ready")
    invoke("stop", "web", phase="bye", error=b"exited with 23")
    invoke("stop", "web", phase="bye")
    state.update(containers=[], ipv4_ipam=True, ipv4_ranges=True, auxiliary_addresses=True, publish=True, multiple_ports=True, link_local_ips=True, network_interfaces=True, service_alias_control=True, service_links=True, restart_policies=True)
    (home / "compose.yaml").write_text(f"""services:
  web:
    image: {IMAGE}
    external_links: [remote:cache.dev]
    healthcheck: {{test: [CMD, echo], disable: true, retries: 0, timeout: 2s}}
    expose: [80, 81, "80-82/tcp", "65534-65535/udp"]
    dns: 192.0.2.54
    tty: true
    stdin_open: true
    restart: unless-stopped
    networks:
      default:
        use_service_name_alias: false
        aliases: [public]
        link_local_ips: [169.254.1.2, 169.254.1.3]
        driver_opts: {{com.docker.network.endpoint.ifname: web0}}
    ports: ["8080:80", "0.0.0.0:8053:53/udp", 443, "9000-9004:5000/udp", "+9300-+9301:99-100"]
networks:
  default:
    driver_opts: {{com.docker.network.bridge.host_binding_ipv4: 127.0.0.1}}
    ipam:
      config:
        - subnet: 172.28.0.0/24
          ip_range: 172.28.0.64/26
          aux_addresses: {{router: 172.28.0.65, gateway2: 172.28.0.64}}
""")
    invoke("create", "web", create=True)
    state.update(containers=[], ipv4_ranges=False, multi_ipam=True, network_labels=True, network_binding_defaults=True, named_networks=True, multi_bridge=True, scoped_aliases=True, internal_networks=True, attachable_networks=True)
    (home / "compose.yaml").write_text(f"""services:
  web_api.dev:
    image: {IMAGE}
    restart: any
    networks:
      cache: {{aliases: [front.internal, both], use_service_name_alias: false, gw_priority: 9}}
      storage: {{aliases: [back_end, both], gw_priority: 1, ipv4_address: 172.29.0.7}}
networks:
  cache:
    driver_opts: {{com.docker.network.bridge.host_binding_ipv4: 127.0.0.1}}
    internal: true
    labels: [tier=private, audit]
    attachable: true
    ipam: {{config: [{{subnet: 172.28.0.0/24, gateway: 172.28.0.9}}]}}
  storage:
    ipam: {{config: [{{subnet: 172.29.0.0/24}}]}}
""")
    invoke("create", "web_api.dev", create=True)
    (home / "compose.yaml").write_text("services: {web: {build: .}}")
    cmd = [binary, "compose", "-p", "demo"]
    for flags, value, expected in (([], "1", b"demo_web"), (["--compatibility"], "", b"demo_web"),
                                   (["--compatibility=false"], "", b"demo-web")):
        output = subprocess.check_output([*cmd, *flags, "config", "--images"], cwd=home,
                                         env=dict(env, COMPOSE_COMPATIBILITY=value), timeout=3)
        assert output.strip() == expected, output


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        home = Path(directory)
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), home, listener)
    print("Compose create, scale, no-start and dry-run attachment passed")
