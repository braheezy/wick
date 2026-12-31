"""Read Compose 5.8.1 port and images reports from a disposable engine socket."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import IMAGE, reply, request, snapshot


def exercise(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    (home / "compose.yaml").write_text("services: {web: {image: changed}, job: {image: other}}")
    state = snapshot()
    web = state["containers"][0]
    web.update(image=IMAGE, published=True, bindings=[
        dict(address="loopback", guest=80, host=18001, protocol="udp"),
        dict(address="wildcard", guest=80, host=18000, protocol="tcp")])
    state["containers"].append(dict(web, name="demo-web-2", state="exited", id="b" * 64,
                                    owner=dict(web["owner"], number=2)))
    state["containers"].append(dict(web, name="other-web-1", id="d" * 64,
                                    owner=dict(web["owner"], project="other")))
    image = dict(Id="sha256:" + "1" * 64, RepoTags=["also:tag", IMAGE], Size=321,
                 RepoDigests=["alpine@" + web["digest"]], Created=1700000000)

    static = False

    resource_state = "running"

    def invoke(*args, fail=False, missing=False, named=True, files=()):
        project = [] if "--all-projects" in args or not named else ["-p", "demo"]
        project.extend(files)
        with subprocess.Popen([binary, "compose", *project, *args], cwd=home, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
                reply(conn, "200 OK", json.dumps(state).encode())
                if args[0] == "ls" and "-q" not in args and state.get("container_list"):
                    conn, _ = request(listener, "GET", "/v1.52/containers/json?all=1")
                    def item(identity, files):
                        return dict(Id=identity, Command="", Status="", State="running", Created=0,
                                    Labels={"com.docker.compose.project.config_files": files})
                    entries = [item("e" * 64, "stale"), item(web["id"], "/base.yml,/override.yml"),
                               item("d" * 64, "invalid\nlabel")]
                    reply(conn, "200 OK", json.dumps(entries).encode())
                if args[:2] == ("alpha", "generate"):
                    if "demo-helper-1" in args:
                        peer = "container:" + web["id"]
                        host = dict(NetworkMode=peer, PidMode=peer, IpcMode=peer,
                                    LogConfig=dict(Type="syslog", Config={"tag": "app-$MSG"}))
                        conn, _ = request(listener, "GET", "/v1.52/containers/" + helper["id"] + "/json")
                        config = dict(Image="alpine", Labels={"com.docker.compose.depends_on": helper_edges})
                        reply(conn, "200 OK", json.dumps(dict(Id=helper["id"], Config=config, HostConfig=host)).encode())
                    for record in state["containers"][:2]:
                        if record["name"] not in args:
                            continue
                        conn, _ = request(listener, "GET", "/v1.52/containers/" + record["id"] + "/json")
                        config = dict(Image="alpine", Cmd=["echo", "$MSG"], Env=["MSG=hello"], Tty=False)
                        config.update(ExposedPorts={"80/tcp": {}, "80/udp": {}, "53/udp": {}, "8080/tcp": {}},
                                      Hostname=explicit_hostname or record["id"][:12],
                                      StopSignal="SIGINT", StopTimeout=7, Domainname="example.test",
                                      Labels={"team": "qa-$MSG", "com.docker.compose.project": "demo",
                                              "desktop.docker.io/id": "internal"},
                                      Healthcheck=dict(Test=["CMD-SHELL", "echo $MSG"], Interval=1500000000,
                                                       Timeout=500000000, StartPeriod=2000000000,
                                                       StartInterval=250000000, Retries=4))
                        if explicit_hostname:
                            config["Healthcheck"] = dict(Test=["NONE"], StartInterval=250000000)
                        front = dict(Aliases=[record["name"], "web", "api"], GwPriority=-2,
                                     WickAuxAddresses={"router": "172.28.0.64"},
                                     IPAddress="172.28.0." + str(64 + record["owner"]["number"]),
                                     IPPrefixLen=24, Gateway="172.28.0.9", WickIPRange="172.28.0.64/26",
                                     DriverOpts={"com.docker.network.endpoint.ifname": "data0"})
                        if static:
                            front.update(WickBindingDefault="127.0.0.1", WickNetworkLabels={"com.docker.compose.project": "demo",
                                                            "com.docker.compose.network": "public", "role": "test"},
                                         Aliases=[record["name"], "api"], IPAddress="", MacAddress="02:42:ac:11:00:07",
                                         IPAMConfig=dict(IPv4Address="172.28.0.7", LinkLocalIPs=["169.254.5.6"]))
                        settings = dict(Networks=dict(front=front))
                        mounts = [dict(Type="bind", Source=str(home / "src"), RW=False, Destination="/app"),
                                  dict(Type="bind", Source="/host_mnt/tmp/token", RW=False, Destination="/run/secrets/token"),
                                  dict(Type="volume", Name="data", Source="data", RW=True, Destination="/data"),
                                  dict(Type="volume", Name="anon" + record["id"][:20], Source="/var/lib/cache",
                                       RW=True, Destination="/cache"),
                                  dict(Type="image", Source="assets:local", RW=False, Destination="/assets")]
                        reply(conn, "200 OK", json.dumps(dict(Id=record["id"], Config=config, NetworkSettings=settings,
                              HostConfig=dict(IpcMode="shareable", ReadonlyRootfs=True, Init=True, ShmSize=8388608,
                                              Annotations={"team": "$MSG"}, GroupAdd=["1001"],
                                              SecurityOpt=["no-new-privileges"], CapDrop=["ALL"],
                                              Sysctls={"net.core.somaxconn": "256"},
                                              StorageOpt={"size": "1048576"},
                                              Memory=67108864, MemoryReservation=33554432, PidsLimit=32,
                                              NanoCpus=500000000, CpuShares=128, Umask=0o027,
                                              Ulimits=[dict(Name="nofile", Soft=256, Hard=512)],
                                  Dns=["1.1.1.1"], DnsSearch=["internal.test"], DnsOptions=["ndots:1"],
                                  ExtraHosts=["cache:10.0.0.9"], Tmpfs={"/scratch": "size=4096,mode=700"},
                                  RestartPolicy=dict(Name="on-failure", MaximumRetryCount=3),
                                  LogConfig=dict(Type="local", Config={"max-size": "1m"}),
                                  Mounts=[dict(Type="image", Target="/assets", ImageOptions=dict(Subpath="static")),
                                          dict(Type="volume", Target="/data", VolumeOptions=dict(NoCopy=True, Subpath="logs"))],
                                  PortBindings={
                                  "80/tcp": [dict(HostIp="0.0.0.0", HostPort="")],
                                  "80/udp": [dict(HostIp="127.0.0.1", HostPort="18000-18100")]}), Mounts=mounts)).encode())
                if args[0] == "stats":
                    for item in state["containers"]:
                        if item["state"] != "running" and ("-a" not in args or "--aggregate" in args or "--all-projects" in args):
                            continue
                        if item["owner"]["project"] != "demo" and "--all-projects" not in args:
                            continue
                        conn, _ = request(listener, "GET", "/v1.52/containers/" + item["id"] + "/stats?stream=false")
                        if missing and item is web:
                            reply(conn, "404 Not Found", b'{"message":"removed"}')
                            continue
                        sample = dict(id=item["id"], memory_stats=dict(usage=1536, limit=2048, stats=dict(inactive_file=512)),
                                      networks=dict(eth0=dict(rx_bytes=1000, tx_bytes=100),
                                                    eth1=dict(rx_bytes=500, tx_bytes=900)),
                                      blkio_stats=dict(io_service_bytes_recursive=[
                                          dict(op="Read", value=2000000), dict(op="write", value=5), dict(op="Total", value=2000005)]),
                                      cpu_stats=dict(cpu_usage=dict(total_usage=1000, percpu_usage=[500, 500]),
                                                     system_cpu_usage=20000, online_cpus=0),
                                      precpu_stats=dict(cpu_usage=dict(total_usage=500), system_cpu_usage=10000, online_cpus=2),
                                      pids_stats=dict(current=3))
                        reply(conn, "200 OK", json.dumps(sample).encode())
                if args[0] == "top" and "job" not in args:
                    conn, _ = request(listener, "GET", "/v1.52/containers/" + web["id"] + "/top")
                    processes = [["0", "42", "sleep 42"], ["1000", "90", "sh"]]
                    reply(conn, "200 OK", json.dumps(dict(Titles=["UID", "PID", "CMD"], Processes=processes)).encode())
                if args[0] == "commit" and "--dry-run" not in args and not fail:
                    route = "/v1.52/commit?container=" + web["id"]
                    if "-m" in args:
                        route += ("&repo=docker.io%2Fteam%2Fbackup&tag=v1&author=A%20B"
                                  "&comment=test%20message&pause=0&changes=ENV%20X%3D1&changes=LABEL%20a%3Db")
                    conn, data = request(listener, "POST", route)
                    assert not data
                    reply(conn, "201 Created", json.dumps(dict(Id="sha256:" + "e"*64)).encode())
                if args[0] == "export" and "--dry-run" not in args and not fail:
                    ident = "b" * 64 if "2" in args else web["id"]
                    conn, _ = request(listener, "GET", f"/v1.52/containers/{ident}/export")
                    reply(conn, "200 OK", b"tar-bytes")
                if args[0] == "cp" and "--dry-run" not in args and not fail:
                    if args[-1] == "-":
                        conn, _ = request(listener, "GET", "/v1.52/containers/" + "b"*64 + "/archive?path=")
                        reply(conn, "200 OK", b"archive")
                    else:
                        for item in state["containers"][:2]:
                            route = "/v1.52/containers/" + item["id"] + "/archive?path="
                            conn, _ = request(listener, "HEAD", route)
                            reply(conn, "404 Not Found", b'{"message":"missing"}')
                            conn, data = request(listener, "PUT", route)
                            assert b"local file contents" in data
                            reply(conn, "200 OK")
                if args[0] == "images" and "job" not in args:
                    conn, _ = request(listener, "GET", "/v1.52/images/json")
                    reply(conn, "200 OK", json.dumps([image]).encode())
                if args[0] == "volumes":
                    if "web" in args or "vendor" in args:
                        conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1?resources=1")
                        view = [dict(id=web["id"], state=resource_state, bindings=[],
                                     volumes=[dict(name="cache", created=False)]),
                                dict(id="b" * 64, bindings=[], volumes=[dict(name="data", created=False)])]
                        reply(conn, "200 OK", json.dumps(view).encode())
                    if "vendor" in args:
                        conn, _ = request(listener, "GET", "/v1.52/containers/" + vendor["id"] + "/json")
                        if missing:
                            reply(conn, "404 Not Found", b'{"message":"gone"}')
                        else:
                            mounts = [dict(Type="volume", Name=k) for k in ("data", "other", "data")]
                            mounts.append(dict(Type="bind", Name="cache"))
                            reply(conn, "200 OK", json.dumps(dict(Id=vendor["id"], State=dict(Running=True),
                                                                   Mounts=mounts)).encode())
                    conn, _ = request(listener, "GET", "/v1.52/volumes")
                    volumes = [dict(Name=k, Driver="local", Mountpoint="/data/" + k, Scope="local",
                                    Labels={"com.docker.compose.project": p})
                               for k, p in [("cache", "demo"), ("data", "demo"), ("other", "test")]]
                    reply(conn, "200 OK", json.dumps({"Volumes": volumes}).encode())
                out, err = proc.communicate(timeout=5)
                assert (proc.returncode == 1 if fail else proc.returncode == 0), (args, out, err)
                return out
            finally:
                if proc.poll() is None:
                    proc.kill()

    web["owner"].update(network="front", internal=1, attachable=1)
    explicit_hostname = "api.internal"
    web["name"] = web["owner"]["container_name"] = "frontend"
    custom = json.loads(invoke("alpha", "generate", "--format=json", "frontend"))["services"]["web"]
    assert custom["container_name"] == "frontend" and custom["hostname"] == explicit_hostname
    assert "frontend" not in custom["networks"]["front"]["aliases"]
    (home / "custom.yml").write_bytes(invoke("alpha", "generate", "frontend"))
    loaded = subprocess.check_output([binary, "compose", "-f", "custom.yml", "config", "--format=json"],
                                     cwd=home, env=env)
    identity = json.loads(loaded)["services"]["web"]
    assert identity["healthcheck"] == dict(test=["NONE"], start_period="0s", start_interval="250ms"), identity
    assert identity["container_name"] == "frontend" and identity["hostname"] == explicit_hostname
    web["name"] = "demo-web-1"
    del web["owner"]["container_name"]
    explicit_hostname = None
    generated = invoke("alpha", "generate", "--format=json", "--project-dir", str(home),
                       "--name", "sample", "demo-web-1", web["id"][:12])
    model = json.loads(generated)
    assert model["name"] == "sample" and model["volumes"]["data"]["external"]
    service = model["services"]["web"]
    assert service["labels"] == {"team": "qa-$$MSG"}, service
    assert service["healthcheck"] == dict(test=["CMD-SHELL", "echo $$MSG"], interval="1.5s",
                                          timeout="500ms", start_period="2s", start_interval="250ms", retries=4), service
    assert service["networks"]["front"]["aliases"] == ["web", "api"] and model["networks"]["front"]["internal"]
    assert model["secrets"]["token"]["file"] == "/tmp/token"
    assert service["secrets"] == [dict(source="token", target="/run/secrets/token")]
    assert service["ports"] == ["0.0.0.0::80/tcp", "127.0.0.1:18000-18100:80/udp"], service
    assert service["volumes"][0]["source"] == "./src" and service["command"] == ["echo", "$$MSG"]
    assert service["expose"] == ["53/udp", "8080/tcp"], service
    assert service["volumes"][1]["volume"] == {"nocopy": True, "subpath": "logs"}
    assert service["volumes"][2] == dict(type="volume", target="/cache")
    assert service["volumes"][3]["image"] == {"subpath": "static"}
    assert set(model["volumes"]) == {"data"}
    static = True
    generated = json.loads(invoke("alpha", "generate", "--format=json", "demo-web-1"))
    front = generated["services"]["web"]["networks"]["public"]
    declaration = generated["networks"]["public"]
    assert declaration["driver_opts"] == {"com.docker.network.bridge.host_binding_ipv4": "127.0.0.1"}
    assert declaration["name"] == "front" and declaration["labels"] == {"role": "test"}
    assert declaration["attachable"] and declaration["internal"]
    assert front["use_service_name_alias"] is False and front["aliases"] == ["api"]
    assert front["ipv4_address"] == "172.28.0.7" and front["mac_address"] == "02:42:ac:11:00:07"
    assert front["link_local_ips"] == ["169.254.5.6"] and front["interface_name"] == "data0"
    static = False
    invoke("alpha", "generate", "demo-web-1", "demo-web-2", fail=True)
    replica = state["containers"][1]["owner"]
    replica.update(network="front", internal=1, attachable=1)
    yaml = invoke("alpha", "generate", "demo-web-1", "demo-web-2")
    (home / "generated.yml").write_bytes(yaml)
    cli = [binary, "compose", "-f", "generated.yml"]
    parsed = json.loads(subprocess.check_output([*cli, "config", "--format=json"], cwd=home, env=env))
    restored = parsed["services"]["web"]
    front = restored["networks"]["front"]
    assert front["gw_priority"] == -2 and front["interface_name"] == "data0" and "ipv4_address" not in front
    assert parsed["networks"]["front"]["ipam"]["config"] == [
        dict(subnet="172.28.0.0/24", gateway="172.28.0.9", ip_range="172.28.0.64/26", aux_addresses={"router": "172.28.0.64"})]
    assert "hostname" not in restored and "container_name" not in restored
    assert restored["read_only"] and restored["init"] and restored["scale"] == 2, restored
    assert restored["annotations"] == {"team": "$$MSG"} and restored["group_add"] == ["1001"], restored
    assert restored["security_opt"] == ["no-new-privileges"] and restored["cap_drop"] == ["ALL"]
    assert restored["sysctls"] == {"net.core.somaxconn": "256"} and restored["storage_opt"] == {"size": "1048576"}
    assert int(restored["mem_limit"]) == 67108864 and int(restored["mem_reservation"]) == 33554432
    assert restored["pids_limit"] == 32 and restored["cpu_shares"] == 128 and float(restored["cpus"]) == 0.5
    assert restored["umask"] == 0o027 and restored["ulimits"]["nofile"] == dict(soft=256, hard=512), restored
    assert restored["restart"] == "on-failure:3" and restored["stop_grace_period"] == "7s"
    assert restored["stop_signal"] == "SIGINT" and restored["domainname"] == "example.test"
    assert restored["dns_search"] == ["internal.test"] and restored["dns"] == ["1.1.1.1"]
    assert restored["logging"] == dict(driver="local", options={"max-size": "1m"})
    assert restored["tmpfs"] == ["/scratch:size=4096,mode=700"], restored
    assert restored["expose"] == service["expose"]
    assert restored["volumes"][3]["image"] == {"subpath": "static"}
    # Compose 5.8.1 config re-escapes literal dollars on output.
    assert parsed["services"]["web"]["healthcheck"] == service["healthcheck"], parsed
    assert parsed["services"]["web"]["labels"] == service["labels"], parsed
    assert parsed["secrets"]["token"]["file"] == "/tmp/token", parsed
    helper_edges = "seed:service_completed_successfully:false,web:service_healthy:true"
    helper = dict(web, has_dependencies=True, name="demo-helper-1", id="c" * 64, bindings=[], published=False,
                  owner=dict(web["owner"], service="helper"))
    state["containers"].append(helper)
    for targets, expected in [((), "container:" + web["id"]), (("demo-web-1",), "service:web")]:
        selected = json.loads(invoke("alpha", "generate", "--format=json", "demo-helper-1", *targets))
        joins = selected["services"]["helper"]
        assert all(joins[field] == expected for field in ("network_mode", "pid", "ipc")), joins
        assert "networks" not in joins
        assert joins["logging"] == dict(driver="syslog", options={"tag": "app-$$MSG"}), joins
        if targets:
            assert selected["services"]["web"]["ipc"] == "shareable"
            assert joins["depends_on"] == {"web": dict(condition="service_healthy", restart=True, required=True)}
            (home / "recovered.json").write_text(json.dumps(selected))
            recovered = subprocess.check_output(
                [binary, "compose", "-f", "recovered.json", "config", "--format=json"], cwd=home, env=env)
            assert json.loads(recovered)["services"]["helper"]["depends_on"] == joins["depends_on"]
        else:
            assert "depends_on" not in joins
    helper["optional_dependencies"] = [2, 0, 0, 0]
    # Replica 2 supplies a service dependency but cannot replace a join to replica 1.
    generated = json.loads(invoke("alpha", "generate", "--format=json", "demo-helper-1", "demo-web-2"))
    joins = generated["services"]["helper"]
    assert joins["network_mode"] == "container:" + web["id"]
    assert joins["depends_on"] == {"web": dict(condition="service_healthy", restart=True, required=False)}
    del helper["optional_dependencies"]
    web["owner"]["one_off_service"] = "web"
    generated = json.loads(invoke("alpha", "generate", "--format=json", "demo-helper-1", "demo-web-1"))
    assert "depends_on" not in generated["services"]["helper"]
    del web["owner"]["one_off_service"]
    helper_edges = "helper:service_started:false"
    invoke("alpha", "generate", "demo-helper-1", fail=True)
    helper_edges = "web:invalid:false"
    invoke("alpha", "generate", "demo-helper-1", fail=True)
    state["containers"].pop()
    graph = subprocess.check_output([*cli, "alpha", "viz", "--networks", "--ports", "--image",
                                     "--spaces", "--indentation-size=2"], cwd=home, env=env)
    assert b'  "web" [style=' in graph and b'18000-18100:80 (udp, ingress)' in graph and b'alpine' in graph, graph
    (home / "portable.yml").write_text("""services:
  web:
    image: alpine
    ports:
      - {target: 0}
      - {target: 80, mode: "", protocol: ""}
      - {target: 8080, published: "a&b", protocol: "x<y"}
""")
    graph = subprocess.check_output([binary, "compose", "-f", "portable.yml", "alpha", "viz", "--ports"],
                                    cwd=home, env=env)
    assert b"0 (tcp, ingress)" in graph and b"80 (, )" in graph and b"a&amp;b:8080 (x&lt;y, ingress)" in graph, graph
    del replica["network"], replica["internal"], replica["attachable"]
    del web["owner"]["network"], web["owner"]["internal"], web["owner"]["attachable"]
    row = json.loads(invoke("stats", "--no-stream", "--format=json", "web"))
    assert row["ID"] == web["id"][:12] and row["CPUPerc"] == "10.00%", row
    assert row["MemUsage"] == "1KiB / 2KiB" and row["MemPerc"] == "50.00%", row
    assert row["NetIO"] == "1.5kB / 1kB" and row["BlockIO"] == "2MB / 5B", row
    assert invoke("stats", "--no-stream", r"--format=table {{.Name}}\t{{.CPUPerc}}") == b"NAME\tCPU %\ndemo-web-1\t10.00%\n"
    assert invoke("stats", "--no-stream", "--format={{.ID}}", "--no-trunc") == web["id"].encode() + b"\n"
    assert b"demo-web-1" in invoke("stats", "--no-stream")
    rows = list(map(json.loads, invoke("stats", "--no-stream", "--all-projects", "-a",
                                       "--aggregate", "--format=json").splitlines()))
    assert [(r["Project"], r["Containers"], r["PIDs"]) for r in rows] == [("demo", 2, 3), ("other", 1, 3)]
    assert rows[0]["NetIO"] == "1.5kB / 1kB"
    state["containers"][1]["state"] = "running"
    total = json.loads(invoke("stats", "--no-stream", "--aggregate", "--format=json"))
    assert total == dict(Project="demo", Containers=2, CPUPerc="20.00%", MemUsage="2KiB",
                         NetIO="3kB / 2kB", BlockIO="4MB / 10B", PIDs=6), total
    state["containers"][1]["state"] = "exited"
    state["containers"].reverse()
    rows = list(map(json.loads, invoke("stats", "--no-stream", "--all-projects", "-a", "--format=json").splitlines()))
    assert [(r["Project"], r["Name"], r["PIDs"]) for r in rows] == [
        ("demo", "demo-web-1", 3), ("demo", "demo-web-2", 0), ("other", "other-web-1", 3)]
    assert "ID" not in rows[0] and rows[1]["MemUsage"] == "0B / 0B"
    assert invoke("stats", "--no-stream", "--all-projects").startswith(b"PROJECT\tNAME\t")
    rows = list(map(json.loads, invoke("stats", "--no-stream", "--all-projects", "--format=json", missing=True).splitlines()))
    assert [r["PIDs"] for r in rows] == [0, 3]
    state["containers"].reverse()
    for flags in (["-p", "demo", "stats", "--all-projects"], ["stats", "--aggregate", "web"],
                  ["stats", "--no-stream", "web", "job"], ["stats", "web", "web"],
                  ["stats", "--all-projects", "--format={{.Name}}"]):
        result = subprocess.run([binary, "compose", *flags], env=env, cwd=home, capture_output=True, timeout=3)
        assert result.returncode != 0, result
    (home / "input").write_text("local file contents")
    table = b"SERVICE  #   UID   PID  CMD\nweb      1   0     42   sleep 42\nweb      1   1000  90   sh\n"
    assert invoke("top") == table
    assert invoke("top", "--dry-run", "web") == table
    assert invoke("top", "job") == b""
    assert invoke("commit", "--index=1", "web") == b""
    assert invoke("commit", "-a", "A B", "-m", "test message", "-c", "ENV X=1",
                  "--change", "LABEL a=b", "-p=false", "web", "team/backup:v1", "--index", "1") == b""
    invoke("commit", "--dry-run", "web", "--index=1")
    invoke("commit", "web", fail=True)
    invoke("commit", "web", "--index=3", fail=True)
    assert invoke("export", "--index", "2", "web") == b"tar-bytes"
    assert invoke("export", "web", "--index=1", "-o", "web.tar") == b""
    assert (home / "web.tar").read_bytes() == b"tar-bytes"
    invoke("export", "--dry-run", "--index=1", "--output", "dry.tar", "web")
    assert not (home / "dry.tar").exists()
    invoke("export", "web", "--index=3", fail=True)
    invoke("export", "web", fail=True)
    assert invoke("cp", "--index", "2", "web:/file", "-") == b"archive"
    invoke("cp", "--index", "3", "web:/file", "-", fail=True)
    invoke("cp", "--dry-run", "input", "web:/file")
    invoke("cp", "-a", "-L", "input", "web:/file")
    def event(project, service, ns, oneoff=False, action="start"):
        attrs = {"com.docker.compose.project": project, "com.docker.compose.service": service,
                 "name": "demo-web-1", "image": "alpine"}
        if service == "retired":
            attrs["org.example.version"] = "v" * 3970
            attrs["com.docker.compose.project.config_files"] = "a" * 3970
            attrs["com.docker.compose.config-hash"] = "c" * 64
        if oneoff:
            attrs["com.docker.compose.oneoff"] = "True"
        return json.dumps(dict(Type="container", Action=action, timeNano=ns, time=2,
                               Actor=dict(ID="a"*64, Attributes=attrs))).encode() + b"\n"

    with subprocess.Popen([binary, "compose", "-p", "demo", "events", "--since", "1", "--until", "3",
                           "--json", "--dry-run", "web"], cwd=home, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            conn, _ = request(listener, "GET", "/v1.52/events?filters=")
            reply(conn, "200 OK", b"".join([
                event("demo", "web", 2_000_000_000, oneoff=True),
                event("other", "web", 2_000_000_000), event("demo", "job", 2_000_000_000),
                event("demo", "web", 2_123_000_000), event("demo", "web", 4_000_000_000)]))
            out, err = proc.communicate(timeout=5)
            assert proc.returncode == 0, err
            assert json.loads(out) == dict(action="start", service="web", type="container",
                                           id="a"*64, time="1970-01-01T00:00:02.123Z",
                                           attributes=dict(name="demo-web-1", image="alpine")), out
        finally:
            if proc.poll() is None:
                proc.kill()

    # Project history includes services removed from the current file.
    with subprocess.Popen([binary, "compose", "-p", "demo", "events", "--since", "1", "--until", "3",
                           "--json"], cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        conn, _ = request(listener, "GET", "/v1.52/events?filters=")
        reply(conn, "200 OK", event("demo", "retired", 0, action="destroy"))
        out, err = proc.communicate(timeout=5)
        assert proc.returncode == 0, err
        row = json.loads(out)
        assert row["attributes"]["org.example.version"] == "v" * 3970
        assert "com.docker.compose.project.config_files" not in row["attributes"]
        assert (row["service"], row["action"], row["time"]) == ("retired", "destroy", "1970-01-01T00:00:02Z"), row

    assert invoke("port", "web", "80") == b"0.0.0.0:18000\n"
    assert invoke("port", "--protocol=UDP", "web", "80", "--index=1") == b"127.0.0.1:18001\n"
    assert invoke("port", "web", "--dry-run") == b"80/tcp -> 0.0.0.0:18000\n80/udp -> 127.0.0.1:18001\n"
    invoke("port", "web", "81", fail=True)
    invoke("port", "--index", "2", "web", "80", fail=True)
    assert invoke("images", "web", "-q") == b"1" * 64 + b"\n"
    assert json.loads(invoke("images", "job", "--format=json")) == []
    rows = json.loads(invoke("images", "--dry-run", "--format=json"))
    assert [r["ContainerName"] for r in rows] == ["demo-web-1", "demo-web-2"], rows
    assert rows[0] == dict(ContainerName="demo-web-1", Repository="alpine", Tag="3.22",
                           ID=image["Id"], Size=321, Platform="linux/arm64",
                           Created="2023-11-14T22:13:20Z"), rows
    assert b"demo-web-2" in invoke("images", "--format=table")
    (home / "compose.yaml").unlink()
    assert invoke("ls", "-q", "--filter", "name=^demo$") == b"demo\n"
    assert invoke("ls", "-q", "--filter", " NAME = ^(dem|oth)[a-z]{1,2}$ ") == b"demo\nother\n"
    assert invoke("ls", "-q", "--filter=name=[", "--filter", "name=(?i)^OTH") == b"other\n"
    assert invoke("ls", "-q", "--filter", "name=^[^d].+r$") == b"other\n"
    assert invoke("ls", "-q", "--filter", "name=^d.+r$") == b""
    assert invoke("ls", "-q", "--filter=name=") == b"demo\nother\n"
    assert invoke("ls", "-q", "--filter=name=^demo$", "--filter=name=other") == b"demo\nother\n"
    rows = json.loads(invoke("ls", "-a", "--format=json"))
    assert rows[0] == dict(Name="demo", Status="exited(1), running(1)", ConfigFiles=""), rows
    assert rows[1]["Name"] == "other" and len(rows) == 2
    state["container_list"] = True
    rows = json.loads(invoke("ls", "--format=json"))
    assert [r["ConfigFiles"] for r in rows] == ["/base.yml,/override.yml", ""], rows
    assert b"demo\trunning(1)\t/base.yml,/override.yml\n" in invoke("ls")
    assert invoke("ls", "-q") == b"demo\nother\n"
    del state["container_list"]
    assert invoke("volumes", "-q") == b"cache\ndata\n"
    assert json.loads(invoke("volumes", "web", "--format=json"))["Name"] == "cache"
    assert invoke("volumes", r'--format=table {{.Name | upper}}\t{{.Label "com.docker.compose.project"}}') == (
        b"VOLUME NAME\tproject\nCACHE\tdemo\nDATA\tdemo\n")
    assert invoke("stats", "--no-stream", "--format={{.Name | upper}} {{len .ID}}") == b"DEMO-WEB-1 12\n"
    assert invoke("volumes", "--format={{.Name}}") == b"cache\ndata\n"

    resource_state = "exited"
    assert invoke("volumes", "web", "-q") == b""
    resource_state = "running"
    vendor = dict(web, name="demo-vendor-1", id="e" * 64, owner=None,
                  external=dict(web["owner"], service="vendor"))
    state["containers"].append(vendor)
    assert invoke("volumes", "vendor", "-q") == b"data\n"
    assert invoke("volumes", "vendor", "web", "-q") == b"cache\ndata\n"
    assert invoke("volumes", "vendor", "-q", missing=True) == b""
    state["containers"].pop()
    env["COMPOSE_PROJECT_NAME"] = "demo"
    assert invoke("volumes", "web", "-q", named=False) == b"cache\n"
    assert invoke("stats", "--no-stream", "--format={{.Name}}", named=False) == b"demo-web-1\n"
    del env["COMPOSE_PROJECT_NAME"]
    (home / ".env").write_text("COMPOSE_PROJECT_NAME=demo\n")
    assert invoke("volumes", "-q", named=False) == b"cache\ndata\n"
    (home / ".env").unlink()
    (home / "chosen.yaml").write_text("name: demo\nservices: {web: {image: alpine, profiles: [debug]}}")
    assert invoke("volumes", "web", "-q", files=["-f", "chosen.yaml"]) == b"cache\n"
    for flags in (["-p", "demo", "-f", "missing.yaml"], ["-p", "demo", "-f", "chosen.yaml"],
                  ["-f", "chosen.yaml"]):
        result = subprocess.run([binary, "compose", *flags, "volumes", "unknown"],
                                cwd=home, env=env, capture_output=True, timeout=5)
        assert result.returncode and (b"missing.yaml" in result.stderr or b"service" in result.stderr), result
    env["COMPOSE_FILE"] = "chosen.yaml"
    assert invoke("volumes", "web", "-q") == b"cache\n"
    env["COMPOSE_FILE"] = "absent.yaml"
    result = subprocess.run([binary, "compose", "-p", "demo", "volumes"],
                            cwd=home, env=env, capture_output=True, timeout=5)
    assert result.returncode and b"absent.yaml" in result.stderr, result


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        home = Path(directory)
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), home, listener)
    print("Compose reports, copy and event streaming passed")
