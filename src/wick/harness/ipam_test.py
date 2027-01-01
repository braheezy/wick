"""Exercise static and dynamic IPv4 on a disposable Wick VM."""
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
    config = home / ".docker/config.json"
    config.parent.mkdir()
    config.write_text('{"auths":{"unused":{}}}')

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=45,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def endpoint(name, network):
        return json.loads(run("inspect", name))[0]["NetworkSettings"]["Networks"][network]

    fixture = """services:
  client:
    image: busybox:1.37
    command: ["sleep", "180"]
    extra_hosts: ["router:host-gateway"]
    networks: [dns-net]
  proxy:
    image: busybox:1.37
    command: ["sh", "-ec", "echo ready >/tmp/index.html; exec httpd -f -p 5054 -h /tmp"]
    networks:
      dns-net:
        ipv4_address: 172.20.0.2
        mac_address: "02:42:ac:14:00:02"
        link_local_ips: [169.254.5.6]
networks:
  dns-net:
    ipam:
      config:
        - subnet: 172.20.0.0/24
"""
    stack = ("compose", "-p", "trial")
    try:
        file = home / "compose.yaml"
        file.write_text(fixture)
        for bad in ("172.20.0.0", "172.20.0.1", "172.20.0.255", "172.21.0.2"):
            file.write_text(fixture.replace("172.20.0.2", bad))
            run(*stack, "up", "-d", fail=True)
        file.write_text(fixture.replace("networks: [dns-net]", "networks: {dns-net: {ipv4_address: 172.20.0.2}}"))
        run(*stack, "up", "-d", fail=True)
        file.write_text(fixture)
        one_off = (*stack, "run", "-T", "--rm", "--no-deps", "proxy", "ip", "addr")
        addresses = run(*one_off)
        for expected in ("172.20.0.2/24", "02:42:ac:14:00:02", "169.254.5.6/16"):
            assert expected in addresses, addresses
        run(*stack, "up", "-d")
        run(*one_off, fail=True)
        assert "default via 172.20.0.1" in run("exec", "trial-client-1", "ip", "route")
        assert "172.20.0.1\trouter" in run("exec", "trial-client-1", "cat", "/etc/hosts")
        info = json.loads(run("network", "inspect", "trial_dns-net"))[0]
        assert info["IPAM"]["Config"] == [{"Subnet": "172.20.0.0/24", "Gateway": "172.20.0.1"}], info
        assert {e["IPv4Address"] for e in info["Containers"].values()} == {"172.20.0.2/24", "172.20.0.3/24"}, info
        run(*stack, "up", "-d")
        assert endpoint("trial-proxy-1", "trial_dns-net")["IPAddress"] == "172.20.0.2"
        client = endpoint("trial-client-1", "trial_dns-net")
        assert client["NetworkID"] == info["Id"]
        assert client["IPAddress"] == "172.20.0.3" and client["Gateway"] == "172.20.0.1", client
        for target in ("172.20.0.2", "proxy"):
            assert run("exec", "trial-client-1", "wget", "-T", "3", "-qO-", f"http://{target}:5054").strip() == "ready"
        assert "172.20.0.2" in run("exec", "trial-client-1", "nslookup", "proxy")
        run(*stack, "down", "-t0")
        run("network", "create", "--subnet", "192.168.34.0/29", "--gateway", "192.168.34.6",
            "--ip-range", "192.168.34.4/30", "--aux-address", "router=192.168.34.4",
            "--attachable", "--opt=com.docker.network.bridge.host_binding_ipv4=127.0.0.1", "lab")
        opts = ("run", "-d", "--network", "lab")
        command = ("busybox:1.37", "sleep", "120")
        run(*opts, "--name", "fixed", "--ip", "192.168.34.3", *command)
        for bad in ("192.168.34.3", "192.168.34.4", "192.168.34.6", "192.168.34.7", "192.168.35.1"):
            run(*opts, "--name", "bad", "--ip", bad, *command, fail=True)
        run(*opts, "--name", "auto", *command)
        assert endpoint("auto", "lab")["IPAddress"] == "192.168.34.5"
        assert endpoint("fixed", "lab")["Gateway"] == "192.168.34.6"
        assert "default via 192.168.34.6" in run("exec", "auto", "ip", "route")
        run("stop", "-t0", "fixed")
        run(*opts, "--name", "bad", "--ip", "192.168.34.3", *command, fail=True)
        run("start", "fixed")
        assert endpoint("fixed", "lab")["IPAddress"] == "192.168.34.3"
        run("rm", "-f", "auto", "fixed")
        run("engine", "restart")
        bridge = json.loads(run("network", "inspect", "lab"))[0]
        assert bridge["Attachable"]
        assert bridge["Options"]["com.docker.network.bridge.host_binding_ipv4"] == "127.0.0.1"
        row = bridge["IPAM"]["Config"][0]
        assert row["Gateway"] == "192.168.34.6" and row["IPRange"] == "192.168.34.4/30"
        assert row["AuxiliaryAddresses"] == {"router": "192.168.34.4"}
        run(*opts, "--name", "reuse", "--ip", "192.168.34.3", *command)
        run("rm", "-f", "reuse")
        run("network", "rm", "lab")
    except Exception:
        print(run("ps", "-a"))
        print(run("engine", "logs")[-1200:])
        raise
    finally:
        run("engine", "stop")
