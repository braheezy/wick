"""Verify native multi-bridge DNS, routing and isolation in a disposable Wick VM."""
import json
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
  app:
    image: busybox:1.37
    command: ["sh", "-c", "echo ready >/tmp/index.html && exec httpd -f -h /tmp -p 8080"]
    mac_address: "02:42:ac:11:00:02"
    networks:
      cache: {ipv4_address: 172.28.0.7, interface_name: cache0, priority: 10, aliases: [front, both, front.internal, cache_api], use_service_name_alias: false}
      storage: {interface_name: data0, aliases: [back, both], link_local_ips: [169.254.5.6, 169.254.5.7], gw_priority: 1, mac_address: "02:42:ac:11:00:03"}
  redis:
    image: busybox:1.37
    command: ["sh", "-c", "echo ready >/tmp/index.html && exec httpd -f -h /tmp -p 8080"]
    networks: [cache]
  db:
    image: busybox:1.37
    command: ["sh", "-c", "echo ready >/tmp/index.html && exec httpd -f -h /tmp -p 8080"]
    networks: {storage: {link_local_ips: [169.254.5.8]}}
networks:
  cache:
    internal: true
    labels: {tier: private}
    ipam:
      config: [{subnet: 172.28.0.0/24, gateway: 172.28.0.9}]
  storage:
    ipam:
      config: [{subnet: 172.29.0.0/24, ip_range: 172.29.0.64/26, aux_addresses: {router: 172.29.0.64}}]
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
        app = json.loads(run("inspect", "trial-app-1"))[0]["NetworkSettings"]["Networks"]
        assert set(app) == {"trial_cache", "trial_storage"}, app
        assert app["trial_cache"]["IPAddress"] == "172.28.0.7", app
        assert app["trial_cache"]["Gateway"] == "172.28.0.9", app
        assert app["trial_cache"]["IPAMConfig"]["IPv4Address"] == "172.28.0.7"
        generated = json.loads(compose("alpha", "generate", "--format=json", "trial-app-1"))
        links = generated["services"]["app"]["networks"]
        assert links["cache"]["use_service_name_alias"] is False
        assert links["cache"]["ipv4_address"] == "172.28.0.7"
        assert links["storage"]["interface_name"] == "data0"
        assert "ipv4_address" not in links["storage"]
        assert generated["networks"]["cache"]["labels"] == {"tier": "private"}
        storage_pool = generated["networks"]["storage"]["ipam"]["config"][0]
        assert storage_pool["ip_range"] == "172.29.0.64/26"
        assert storage_pool["aux_addresses"] == {"router": "172.29.0.64"}
        storage = app["trial_storage"]
        assert storage["Gateway"] == "172.29.0.1" and storage["IPAddress"].startswith("172.29.0."), app
        assert 65 <= int(storage["IPAddress"].split(".")[-1]) <= 127, app
        for network, device, mac in [("cache", "cache0", "02:42:ac:11:00:02"),
                                     ("storage", "data0", "02:42:ac:11:00:03")]:
            endpoint = app["trial_" + network]
            assert endpoint["MacAddress"] == mac, endpoint
            observed = execute("app", "ip", "addr", "show", "dev", device)
            assert mac in observed and endpoint["IPAddress"] in observed, observed
        def check_internal():
            assert "default" not in execute("redis", "ip", "route")
            execute("redis", "ip", "route", "get", "192.0.2.1", fail=True)
            assert app["trial_cache"]["IPAddress"] in execute("redis", "nslookup", "front")
            execute("redis", "nslookup", "outside.invalid", fail=True)
            run("exec", "--privileged", "trial-redis-1", "true", fail=True)

        check_internal()
        assert "default" in execute("db", "ip", "route")
        assert "dev data0" in execute("app", "ip", "route", "show", "default")
        local = app["trial_storage"]["IPAMConfig"]["LinkLocalIPs"]
        assert local == ["169.254.5.6", "169.254.5.7"], app
        data = execute("app", "ip", "addr", "show", "dev", "data0")
        for ip in local:
            assert f"{ip}/16" in data, data
            assert "ready" in execute("db", "wget", "-T", "3", "-qO-", f"http://{ip}:8080/")
        for peer, network in [("redis", "cache"), ("db", "storage")]:
            address = app["trial_" + network]["IPAddress"]
            visible, hidden = ("front", "back") if network == "cache" else ("back", "front")
            aliases = app["trial_" + network]["Aliases"]
            assert visible in aliases and hidden not in aliases and "both" in aliases, aliases
            assert ("app" in aliases) == (network == "storage"), aliases
            assert address in execute(peer, "nslookup", visible)
            assert address in execute(peer, "nslookup", "both")
            for alias in ("front.internal", "cache_api"):
                assert (alias in aliases) == (network == "cache")
                if network == "cache":
                    assert address in execute(peer, "nslookup", alias)
                else:
                    execute(peer, "nslookup", alias, fail=True)
            execute(peer, "nslookup", hidden, fail=True)
            execute(peer, "nslookup", "app", fail=network == "cache")
            assert "ready" in execute(peer, "wget", "-T", "3", "-qO-", f"http://{visible}:8080/")
            assert "ready" in execute("app", "wget", "-T", "3", "-qO-", f"http://{peer}:8080/")
        for source, target in [("redis", "db"), ("db", "redis")]:
            execute(source, "nslookup", target, fail=True)
            nets = json.loads(run("inspect", f"trial-{target}-1"))[0]["NetworkSettings"]["Networks"]
            ip = next(iter(nets.values()))["IPAddress"]
            execute(source, "wget", "-T", "3", "-qO-", f"http://{ip}:8080/", fail=True)
        compose("up", "-d")
        compose("restart", "redis")
        check_internal()
        compose("down")
        # Same bridges, opposite routes. DNS must work from either namespace.
        (home / "compose.yaml").write_text("""
services:
  left:
    image: busybox:1.37
    command: [sleep, "180"]
    extra_hosts: ["router:host-gateway"]
    networks: {blue: {gw_priority: 2}, green: {gw_priority: 1}}
  right:
    image: busybox:1.37
    command: [sleep, "180"]
    extra_hosts: ["router:host-gateway"]
    networks: {blue: {gw_priority: 1}, green: {gw_priority: 2}}
networks:
  blue: {ipam: {config: [{subnet: 172.28.0.0/24}]}}
  green: {ipam: {config: [{subnet: 172.29.0.0/24}]}}
""")
        compose("up", "-d")
        for service, other, gateway in [("left", "right", "172.28.0.1"), ("right", "left", "172.29.0.1")]:
            endpoints = json.loads(run("inspect", f"trial-{service}-1"))[0]["NetworkSettings"]["Networks"]
            selected = max(endpoints.values(), key=lambda endpoint: endpoint["GwPriority"])
            assert selected["Gateway"] == gateway and selected["GwPriority"] == 2, endpoints
            assert gateway in execute(service, "ip", "route", "show", "default")
            assert gateway + "\trouter" in execute(service, "cat", "/etc/hosts")
            assert "172.28." in execute(service, "nslookup", other)
        compose("restart", "right")
        assert "172.29.0.1" in execute("right", "ip", "route", "show", "default")
        compose("down")
    except Exception:
        print(run("engine", "logs")[-1000:])
        raise
    finally:
        run("engine", "stop")
