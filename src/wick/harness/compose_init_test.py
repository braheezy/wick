"""Check ordered Compose pre_start one-offs using a disposable Engine."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import IMAGE, IDENTITY, reply, request, snapshot


def exercise(binary, home, listener, fail):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    library = home / "library"
    (library / "input").mkdir(parents=True, exist_ok=True)
    for folder, origin in ((home, "root"), (library, "library")):
        (folder / "init.env").write_text(f"ORIGIN={origin}\n")
        (folder / "init.labels").write_text(f"origin={origin}\n")
    (library / "base.yml").write_text(f"""
services:
  web:
    image: {IMAGE}
    scale: 2
    depends_on: {{seed: {{condition: service_started, required: false}}}}
    volumes: [data:/data, /per-replica]
    environment: {{ROLE: web, MODE: test}}
    command: [serve]
    pre_start:
      - command: echo prepare
        environment: {{ROLE: prepare}}
        volumes_from: [seed:ro]
        pid: service:seed
        networks: {{default: {{aliases: [preparing], ipv4_address: 172.28.0.7, mac_address: "02:42:ac:11:00:07", link_local_ips: [169.254.5.6]}}}}
        env_file:
          - {{path: init.env, format: .env}}
          - {{path: absent.env, format: custom, required: false}}
        label_file: init.labels
        volumes: [data:/override, ./input:/input:ro]
      - command: echo shared
        volumes_from: [container:custom-seed:ro]
        env_file: [{{path: ~/init.env, format: ""}}]
        label_file: ~/init.labels
        volumes: ["~/library/input:/home-input:ro"]
        ipc: service:seed
      - image: busybox
        network_mode: service:seed
        command: [echo, check]
        per_replica: true
""")
    source = "include: [library/base.yml]" if fail else "services: {web: {extends: {file: library/base.yml, service: web}}}"
    (home / "layer.env").write_text('LAYER="standard" # omit\n')
    (home / "compose.yaml").write_text(source + f"""
---
services:
  seed:
    image: {IMAGE}
    container_name: custom-seed
    ipc: shareable
    env_file: [layer.env, {{path: layer.env, format: raw}}]
    environment: [KEEP=yes, MODE=initial]
    extra_hosts: ["one=192.0.2.1,[::1]"]
    dns_opt: [rotate]
    tmpfs: [/private-seed]
    configs: [seed-settings]
    volumes: [seed:/seed, seed:/override, /cache]
configs: {{seed-settings: {{content: "private"}}}}
networks:
  default: {{ipam: {{config: [{{subnet: 172.28.0.0/24}}]}}}}
volumes:
  seed: {{name: demo-seed}}
  data: {{name: demo-data}}
---
services:
  seed:
    env_file: layer.env
    environment: MODE=overridden
    extra_hosts: two=192.0.2.2
    dns_opt: timeout:2
---
services:
  seed:
    dns_opt: {{"ndots:1": null, rotate: null}}
    environment: {{STAGE: [release, debug]}}
---
services:
  seed:
    environment: false
    dns_opt: 42
    extra_hosts: false
    env_file: 0
    tmpfs: false
""")
    state = snapshot()
    state.update(export_path=str(home), shared_project=True, live_paths=True, containers=[],
                 extra_hosts=True, resolver_settings=True,
                 inline_configs=True, mount_limits=True, tmpfs_targets=True, container_labels=True,
                 dependency_labels=True, optional_dependencies=True, volumes=True, multiple_mounts=True,
                 ipv4_ipam=True, network_interfaces=True, link_local_ips=True,
                 service_pid=True, service_network=True, service_ipc=True, container_volumes=True)
    state["images"] *= 2
    prefix = "/v1.52/containers/"
    with subprocess.Popen([binary, "compose", "-p", "demo", "--parallel", "1", "up", "-d"],
                          cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
            reply(conn, "200 OK", json.dumps(state).encode())
            conn, data = request(listener, "POST", prefix + "create?name=custom-seed")
            create = json.loads(data)
            assert create["WickDependsOn"] == ""
            assert "WickOptionalDependencies" not in create
            assert {"KEEP=yes", "MODE=overridden", "LAYER=standard"} <= set(create["Env"]) and "MODE=initial" not in create["Env"]
            assert create["HostConfig"]["ExtraHosts"] == ["one:192.0.2.1", "one:::1", "two:192.0.2.2"]
            assert create["HostConfig"]["DnsOptions"] == ["rotate", "timeout:2", "ndots:1"]
            assert "STAGE=release" in create["Env"]
            assert not any(name.split("=")[0] == "false" for name in create["Env"])
            assert json.loads(data)["WickCompose"]["allocation"]["reserved"] == [0xac1c0007]
            seed = "e" * 64
            shared = next(m["Source"] for m in json.loads(data)["HostConfig"]["Mounts"] if m["Target"] == "/cache")
            assert shared.startswith("anon")
            reply(conn, "201 Created", json.dumps(dict(Id=seed)).encode())
            conn, _ = request(listener, "POST", prefix + seed + "/start")
            reply(conn, "204 No Content")
            state["images"] = state["images"][:1]
            state["containers"] = [dict(snapshot()["containers"][0], id=seed,
                                        name="custom-seed", owner=json.loads(data)["WickCompose"])]
            parent_sources = {}
            for i, (image, action) in enumerate([(IMAGE, "prepare"), (IMAGE, "shared"), ("busybox", "check"),
                                                   ("busybox", "check")]):
                conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1?images=" + image)
                state["images"][0]["name"] = image
                state["image_volumes"] = image == "busybox"
                reply(conn, "200 OK", json.dumps(state).encode())
                if image == "busybox":
                    conn, _ = request(listener, "GET", "/v1.52/images/busybox/json")
                    reply(conn, "200 OK", b'{"Config":{"Volumes":{"/scratch":{}}}}')
                if not i:
                    conn, _ = request(listener, "GET", prefix + seed + "/json")
                    reply(conn, "200 OK", json.dumps(dict(Id=seed, Mounts=[
                        dict(Type="volume", Name=shared, Destination="/cache")])).encode())
                conn, data = request(listener, "POST", prefix + "create?name=")
                spec = json.loads(data)
                assert not spec.get("WickConfigs") and not spec["HostConfig"].get("Tmpfs"), spec
                if i == 1:
                    assert spec["HostConfig"]["VolumesFrom"] == [seed + ":ro"], spec
                assert spec["Image"] == image and spec["Cmd"] == ["echo", action], spec
                assert spec["WickCompose"]["one_off_service"] == "web", spec
                assert not spec["HostConfig"].get("AutoRemove"), spec
                mode = ("PidMode", "IpcMode", "NetworkMode", "NetworkMode")[i]
                assert spec["HostConfig"][mode] == "container:custom-seed", spec
                aliases = (["web", "preparing"], ["web"], [], [])[i]
                assert spec.get("WickNetworkAliases", []) == aliases, spec
                mounts = {m["Target"]: m for m in spec["HostConfig"]["Mounts"]}
                private = mounts.pop("/per-replica")["Source"]
                assert private.startswith("anon") and private != shared
                replica = max(1, i - 1)
                assert parent_sources.setdefault(replica, private) == private
                assert len(set(parent_sources.values())) == replica
                assert mounts["/data"]["Source"] == "demo-data", mounts
                if not i:
                    assert spec["WickCompose"]["allocation"]["ip"] == 0xac1c0007, spec
                    assert spec["WickMacAddresses"] == ["02:42:ac:11:00:07"], spec
                    assert spec["WickLinkLocal"]["ips"][0] == 0xa9fe0506, spec
                    assert mounts["/cache"]["Source"] == shared and mounts["/cache"]["ReadOnly"], mounts
                    assert mounts["/seed"]["Source"] == "demo-seed" and mounts["/seed"]["ReadOnly"], mounts
                    assert "ORIGIN=library" in spec["Env"], spec
                    assert spec["Labels"]["origin"] == "library", spec
                    assert mounts["/input"]["Source"] == str(library / "input") and mounts["/input"]["ReadOnly"], mounts
                    assert mounts["/override"]["Source"] == "demo-data", mounts
                elif i == 1:
                    assert "ORIGIN=root" in spec["Env"] and spec["Labels"]["origin"] == "root", spec
                    assert set(mounts) == {"/data", "/home-input"}, mounts
                    assert mounts["/home-input"]["Source"] == str(library / "input"), mounts
                else:
                    assert set(mounts) == {"/data", "/scratch"}, mounts
                    scratch = mounts["/scratch"]["Source"]
                    assert scratch.startswith("anon") and scratch != private
                assert "MODE=test" in spec["Env"]
                assert ("ROLE=web" if i else "ROLE=prepare") in spec["Env"]
                token = ("b" if i else "c") * 64
                reply(conn, "201 Created", json.dumps(dict(Id=token)).encode())
                conn, _ = request(listener, "POST", prefix + token + "/start")
                reply(conn, "204 No Content")
                conn, _ = request(listener, "POST", prefix + token + "/wait?condition=not-running")
                reply(conn, "200 OK", json.dumps(dict(StatusCode=23 if fail else 0)).encode())
                conn, _ = request(listener, "DELETE", prefix + token + ("?force=1" if fail else ""))
                reply(conn, "204 No Content")
                if image == "busybox":
                    conn, _ = request(listener, "DELETE", "/v1.52/volumes/" + scratch)
                    reply(conn, "204 No Content")
                if fail:
                    conn, _ = request(listener, "POST", prefix + seed + "/stop")
                    reply(conn, "204 No Content")
                    conn, _ = request(listener, "DELETE", prefix + seed)
                    reply(conn, "204 No Content")
                    break
                if i < 2:
                    continue
                replica = i - 1
                conn, data = request(listener, "POST", prefix + f"create?name=demo-web-{replica}")
                assert json.loads(data)["WickDependsOn"] == "seed:service_started:false"
                assert json.loads(data)["WickOptionalDependencies"] == [1, 0, 0, 0]
                assert json.loads(data)["Cmd"] == ["serve"]
                assert next(m["Source"] for m in json.loads(data)["HostConfig"]["Mounts"]
                            if m["Target"] == "/per-replica") == parent_sources[replica]
                parent = IDENTITY if replica == 1 else "d" * 64
                reply(conn, "201 Created", json.dumps(dict(Id=parent)).encode())
                conn, _ = request(listener, "POST", prefix + parent + "/start")
                reply(conn, "204 No Content")
            out, err = proc.communicate(timeout=5)
            assert (proc.returncode != 0) == fail, (out, err)
            if fail:
                assert b"pre_start[0]" in err and b"23" in err, err
        finally:
            if proc.poll() is None:
                proc.kill()
            elif proc.returncode and not fail and not proc.stderr.closed:
                print(proc.stderr.read(), file=sys.stderr)


def scaled_joins(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    (home / "compose.yaml").write_text(f"""services:
  seed: {{image: {IMAGE}, ipc: shareable, scale: 2}}
  side: {{image: {IMAGE}, pid: service:seed, ipc: service:seed, network_mode: service:seed, volumes_from: [seed:ro]}}
  web: {{image: {IMAGE}, scale: 2, links: [seed:source]}}
""")
    state = dict(snapshot(), containers=[], service_pid=True, service_network=True, service_ipc=True,
                 service_links=True, dependency_labels=True)
    state["images"] *= 3
    cli = [binary, "compose", "-p", "demo", "--parallel", "1", "create"]
    with subprocess.Popen(cli, cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
            reply(conn, "200 OK", json.dumps(state).encode())
            for i, name in enumerate(("seed-1", "seed-2", "side-1", "web-1", "web-2")):
                conn, data = request(listener, "POST", "/v1.52/containers/create?name=demo-" + name)
                host = json.loads(data)["HostConfig"]
                if name == "side-1":
                    assert json.loads(data)["WickDependsOn"] == "seed:service_started:true"
                    assert "WickOptionalDependencies" not in json.loads(data)
                    for mode in ("PidMode", "NetworkMode", "IpcMode"):
                        assert host[mode] == "container:demo-seed-1", host
                if name.startswith("web-"):
                    suffix = name[-1]
                    assert set(host["Links"]) == {
                        f"demo-seed-{replica}:{alias}" for replica in (1, 2)
                        for alias in ("source", f"seed-{suffix}", f"demo-seed-{suffix}")
                    }, host
                reply(conn, "201 Created", json.dumps({"Id": "abcde"[i] * 64}).encode())
            out, err = proc.communicate(timeout=5)
            assert proc.returncode == 0, (out, err)
        finally:
            if proc.poll() is None:
                proc.kill()
            elif proc.returncode and not proc.stderr.closed:
                print(proc.stderr.read(), file=sys.stderr)


def explicit_joins(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    (home / "compose.yaml").write_text(f"""services:
  side: {{image: {IMAGE}, pid: container:demo-web-2, ipc: container:{IDENTITY[:12]}, network_mode: container:{IDENTITY}}}
""")
    state = dict(snapshot(), service_pid=True, service_network=True, service_ipc=True, container_namespaces=True)
    target = state["containers"][0]
    target["name"] = "demo-web-2"
    target["owner"]["number"] = 2
    cli = [binary, "compose", "-p", "demo", "create"]
    with subprocess.Popen(cli, cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
            reply(conn, "200 OK", json.dumps(state).encode())
            conn, data = request(listener, "POST", "/v1.52/containers/create?name=demo-side-1")
            host = json.loads(data)["HostConfig"]
            for mode in ("PidMode", "NetworkMode", "IpcMode"):
                assert host[mode] == "container:" + IDENTITY, host
            reply(conn, "201 Created", json.dumps({"Id": "b" * 64}).encode())
            out, err = proc.communicate(timeout=5)
            assert proc.returncode == 0, (out, err)
        finally:
            if proc.poll() is None:
                proc.kill()
            elif proc.returncode and not proc.stderr.closed:
                print(proc.stderr.read(), file=sys.stderr)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, socket.socket(socket.AF_UNIX) as listener:
        listener.bind(tmp + "/sock")
        listener.settimeout(4)
        listener.listen()
        for fail in (False, True):
            exercise(Path(sys.argv[1]).resolve(), Path(tmp), listener, fail)
        scaled_joins(Path(sys.argv[1]).resolve(), Path(tmp), listener)
        explicit_joins(Path(sys.argv[1]).resolve(), Path(tmp), listener)
