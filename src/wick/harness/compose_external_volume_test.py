"""Check Compose volume ownership against a disposable Engine API v1.52 socket."""
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

from compose_menu_test import IDENTITY, IMAGE, reply, request, snapshot


def exercise(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    (home / "compose.yaml").write_text(f"""services:
  web:
    image: {IMAGE}
    volumes:
      - discarded:/data//
      - files:/tmp/../files:ro
      - managed:/./data:nocopy
      - type: volume
        source: shared
        target: /mnt//../shared/
        volume: {{nocopy: true, subpath: app/logs}}
volumes:
  managed: {{name: demo-data, driver: local, labels: [tier=db]}}
  files: {{driver: local, driver_opts: {{type: none, o: bind, device: ./files}}}}
  shared: {{external: {{}}, name: common}}
""")
    (home / "files").mkdir()
    state = dict(snapshot(), export_path=str(home), live_paths=True, shared_project=True, volumes=True, multiple_mounts=True, volume_subpath=True, anonymous_labels=True, volume_labels=True, containers=[])

    def invoke(*args, missing=False):
        command = [binary, "compose", "-p", "demo", "--progress=plain", *args]
        with subprocess.Popen(command, env=env, cwd=home, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
                reply(conn, "200 OK", json.dumps(state).encode())
                if args[0] == "down":
                    conn, _ = request(listener, "GET", "/v1.52/volumes/demo-data")
                    reply(conn, "200 OK", b'{"Name":"demo-data","Labels":{"com.docker.compose.project":"demo"}}')
                    conn, _ = request(listener, "DELETE", "/v1.52/volumes/demo-data")
                    reply(conn, "204 No Content")
                else:
                    conn, _ = request(listener, "GET", "/v1.52/volumes/common")
                    if missing:
                        reply(conn, "404 Not Found", b'{"message":"missing"}')
                    else:
                        reply(conn, "200 OK", b'{"Name":"common"}')
                        conn, body = request(listener, "POST", "/v1.52/containers/create?name=demo-web-1")
                        reply(conn, "201 Created", json.dumps({"Id": IDENTITY}).encode())
                        mounts = json.loads(body)["HostConfig"]["Mounts"]
                        assert [m["Target"] for m in mounts] == ["/data", "/files", "/shared"], mounts
                        assert [m["Source"] for m in mounts] == ["demo-data", str(home / "files"), "common"], mounts
                        assert mounts[1]["Type"] == "bind" and mounts[1]["ReadOnly"], mounts
                        assert not (mounts[1].get("BindOptions") or {}).get("CreateMountpoint"), mounts
                        assert mounts[0]["VolumeOptions"]["NoCopy"] is True
                        assert mounts[0]["VolumeOptions"]["Labels"] == {
                            "com.docker.compose.project": "demo", "com.docker.compose.volume": "managed", "tier": "db"}
                        assert mounts[2]["VolumeOptions"] == {"WickExternal": True, "NoCopy": True, "Subpath": "app/logs"}
                out, err = proc.communicate(timeout=5)
                assert not select.select([listener], [], [], 0)[0], args
                if missing:
                    assert proc.returncode and b"missing external volume" in err, (args, out, err)
                else:
                    assert proc.returncode == 0, (args, out, err)
            finally:
                if proc.poll() is None:
                    proc.kill()

    invoke("create", missing=True)
    invoke("create")
    invoke("down", "-v")
    assert (home / "files").is_dir()

    (home / "compose.yaml").write_text(f"""services:
  backup: {{image: {IMAGE}, volumes_from: [web:rw]}}
  web: {{image: {IMAGE}, volumes_from: [db:ro]}}
  db:
    image: {IMAGE}
    scale: 2
    tmpfs: [/private-db]
    secrets: [{{source: unused, target: /run/secrets/password}}, password, {{source: password, uid: "", x-note: db}}]
    configs: [{{source: unused, target: /defaults}}, defaults, {{source: settings, target: /etc/app.ini/}}, embedded, {{source: embedded, gid: "", x-note: db}}]
    volumes: ["managed:/data:ro,rw", "./public:/public:rw,rprivate,ro", {{type: volume, target: /cache, x-note: db, volume: {{labels: [tier=cache], x-note: private}}}}]
secrets:
  unused: {{file: ./missing-secret}}
  password: {{environment: FIXTURE_PASSWORD}}
configs:
  unused: {{file: ./missing-config}}
  defaults: {{file: defaults}}
  settings: {{file: settings}}
  embedded: {{content: "private"}}
volumes:
  managed: {{name: demo-data}}
""")
    for key in ("defaults", "settings"):
        (home / key).write_text("db only")
    env["FIXTURE_PASSWORD"] = "fixture-value"
    state.update(runtime_secrets=True, inline_configs=True, mount_limits=True, tmpfs_targets=True)
    (home / "public").mkdir()
    state.update(export_path=str(home), live_paths=True, shared_project=True)
    state["images"] *= 3
    shared = None
    retained = []
    for reuse in (False, True):
        state["containers"] = retained.copy()
        with subprocess.Popen([binary, "compose", "-p", "demo", "--parallel", "1", "create", "backup"], env=env,
                              cwd=home, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
                reply(conn, "200 OK", json.dumps(state).encode())
                if reuse:
                    conn, _ = request(listener, "GET", f"/v1.52/containers/{IDENTITY}/json")
                    details = {"Id": IDENTITY, "Mounts": [{"Type": "volume", "Name": shared, "Destination": "/cache"}]}
                    reply(conn, "200 OK", json.dumps(details).encode())
                for i, number in ((0, 1), (0, 2), (1, 1), (2, 1)):
                    name = ("db", "web", "backup")[i]
                    if reuse and i < 2 and number == 1:
                        continue
                    conn, body = request(listener, "POST", f"/v1.52/containers/create?name=demo-{name}-{number}")
                    reply(conn, "201 Created", json.dumps({"Id": ("abc"[i] if number == 1 else "d") * 64}).encode())
                    mounts = {m["Target"]: m for m in json.loads(body)["HostConfig"]["Mounts"]}
                    if i < 2 and number == 1:
                        retained.append(dict(snapshot()["containers"][0], id="abc"[i] * 64,
                                             name=f"demo-{name}-1", owner=json.loads(body)["WickCompose"]))
                    payload = json.loads(body)
                    assert bool(payload.get("WickSecrets")) == (i == 0)
                    assert bool(payload.get("WickConfigs")) == (i == 0), payload
                    assert bool(payload["HostConfig"].get("Tmpfs")) == (i == 0), payload
                    expected = {"/cache", "/data", "/public"}
                    if i == 0:
                        expected.update(("/defaults", "/etc/app.ini"))
                        assert all(mounts[k]["WickPrivate"] for k in ("/defaults", "/etc/app.ini"))
                        assert not mounts["/public"].get("WickPrivate")
                    assert set(mounts) == expected, mounts
                    cache = mounts["/cache"]
                    if i == 0:
                        assert cache["VolumeOptions"]["Labels"] == {"tier": "cache"}, cache
                        if number == 2:
                            assert cache["Source"].startswith("anon") and cache["Source"] != shared, cache
                            continue
                        shared = cache["Source"]
                        assert shared.startswith("anon") and len(shared) == 24, cache
                    assert cache["Source"] == shared and bool(cache.get("ReadOnly")) == (i != 0), mounts
                    assert mounts["/data"]["Source"] == "demo-data", mounts
                    assert bool(mounts["/data"].get("ReadOnly")) == (name != "db"), mounts
                    assert mounts["/public"]["Source"] == str(home / "public") and mounts["/public"]["ReadOnly"], mounts
                out, err = proc.communicate(timeout=5)
                assert not proc.returncode, (out, err)
            finally:
                if proc.poll() is None:
                    proc.kill()

    # A stopped replica can supply storage without a startup edge.
    (home / "compose.yaml").write_text(f"""services:
  side: {{image: {IMAGE}, volumes: [storage:/data], volumes_from: [container:demo-db-2:rw]}}
  reader: {{image: {IMAGE}, volumes_from: [side:ro, container:{IDENTITY[:12]}:ro]}}
volumes:
  storage: {{}}
""")
    source = dict(snapshot()["containers"][0], name="demo-db-2", state="exited")
    source["owner"].update(service="db", number=2)
    state.update(container_volumes=True, containers=[source], images=state["images"][:2])
    cli = [binary, "compose", "-p", "demo", "--parallel", "1", "create"]
    with subprocess.Popen(cli, cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
            reply(conn, "200 OK", json.dumps(state).encode())
            for name, mode, letter in (("side", "rw", "b"), ("reader", "ro", "c")):
                conn, body = request(listener, "POST", f"/v1.52/containers/create?name=demo-{name}-1")
                host = json.loads(body)["HostConfig"]
                expected = [IDENTITY + ":" + mode] * (2 if name == "reader" else 1)
                assert host["VolumesFrom"] == expected, host
                mount, = host["Mounts"]
                assert mount["Target"] == "/data"
                assert mount.get("WickLaterSources", 0) == (1 if name == "reader" else 0), mount
                reply(conn, "201 Created", json.dumps({"Id": letter * 64}).encode())
            out, err = proc.communicate(timeout=5)
            assert not proc.returncode, (out, err)
        finally:
            if proc.poll() is None:
                proc.kill()
            elif proc.returncode and not proc.stderr.closed:
                print(proc.stderr.read(), file=sys.stderr)


def image_defaults(binary, home, listener):
    env = dict(HOME=str(home), PATH=os.environ["PATH"], DOCKER_HOST=f"unix://{home}/sock")
    file = home / "compose.yaml"
    file.write_text(f"""services:
  db: {{image: {IMAGE}, scale: 2, volumes: [store:/data]}}
  reader: {{image: {IMAGE}, volumes_from: [db:ro]}}
volumes:
  store: {{}}
""")
    state = dict(snapshot(), volumes=True, image_volumes=True, multiple_mounts=True, containers=[])
    state["images"] *= 2
    cli = [binary, "compose", "-p", "demo", "--parallel", "1", "up", "--no-start"]
    config = dict(Volumes={"/data": {}, "/cache/": {}})
    names = []
    for phase in ("create", "reuse", "renew"):
        args = [] if phase == "create" else ["--force-recreate"]
        if phase == "renew":
            args.append("--renew-anon-volumes")
        with subprocess.Popen(cli + args, cwd=home, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
                if phase == "create":
                    missing = dict(state, images=[dict(row, digest=None) for row in state["images"]])
                    reply(conn, "200 OK", json.dumps(missing).encode())
                    conn, _ = request(listener, "POST", "/v1.52/images/create?fromImage=alpine&tag=3.22")
                    reply(conn, "200 OK", b'{"status":"Digest: sha256:' + b'e' * 64 + b'"}\n')
                    conn, _ = request(listener, "GET", "/v1.52/wick/compose/v1")
                reply(conn, "200 OK", json.dumps(state).encode())
                conn, _ = request(listener, "GET", f"/v1.52/images/{IMAGE}/json")
                reply(conn, "200 OK", json.dumps(dict(Config=config)).encode())
                if phase == "reuse":
                    for row, source in zip(state["containers"], names):
                        conn, _ = request(listener, "GET", f"/v1.52/containers/{row['id']}/json")
                        reply(conn, "200 OK", json.dumps(dict(Id=row["id"], Mounts=[
                            dict(Type="volume", Destination="/cache", Name=source)])).encode())
                for _ in state["containers"]:
                    conn, _ = request(listener, "DELETE", "/v1.52/containers/")
                    reply(conn, "204 No Content")
                state["containers"] = []
                sources = []
                for index, name in enumerate(("demo-db-1", "demo-db-2", "demo-reader-1")):
                    conn, data = request(listener, "POST", "/v1.52/containers/create?name=" + name)
                    spec = json.loads(data)
                    row = dict(snapshot()["containers"][0], name=name, id="abc"[index] * 64,
                               state="created", owner=spec["WickCompose"])
                    state["containers"].append(row)
                    reply(conn, "201 Created", json.dumps(dict(Id=row["id"])).encode())
                    mounts = {m["Target"]: m for m in spec["HostConfig"]["Mounts"]}
                    assert set(mounts) == {"/cache", "/data"}, mounts
                    assert mounts["/data"]["Source"] == "demo_store", mounts
                    assert mounts["/cache"]["ReadOnly"] == (index == 2), mounts
                    sources.append(mounts["/cache"]["Source"])
                out, err = proc.communicate(timeout=5)
                assert not proc.returncode, (out, err)
                assert sources[0].startswith("anon") and sources[0] == sources[2] != sources[1], sources
                if phase == "reuse":
                    assert names == sources, (names, sources)
                elif phase == "renew":
                    assert set(names).isdisjoint(sources), (names, sources)
                names = sources
            finally:
                if proc.poll() is None:
                    proc.kill()
                elif proc.returncode and not proc.stderr.closed:
                    print(proc.stderr.read(), file=sys.stderr)


def runtime(binary, path):
    """Use a disposable managed Engine with cached Alpine."""
    with tempfile.TemporaryDirectory() as directory:
        home = Path(directory)
        project = "volumes-" + os.urandom(5).hex()
        env = dict(HOME=directory, PATH=os.environ["PATH"], DOCKER_HOST="unix://" + str(path.resolve()))
        (home / "compose.yaml").write_text(f"""services:
  db:
    image: {IMAGE}
    command: [sleep, "300"]
    volumes: [/cache]
  reader:
    image: {IMAGE}
    command: [sleep, "300"]
    volumes_from: [db:ro]
""")

        def stack(*args):
            return subprocess.check_output([binary, "compose", "-p", project, *args],
                                           env=env, cwd=home, timeout=60, text=True).strip()

        try:
            stack("up", "-d")
            reader = stack("ps", "-q", "reader")
            assert reader
            stack("exec", "-T", "db", "sh", "-ec", "echo first >/cache/value")
            stack("up", "-d", "--scale", "db=2")
            assert stack("ps", "-q", "reader") == reader
            stack("exec", "-T", "--index", "2", "db", "sh", "-ec",
                  "test ! -e /cache/value && echo second >/cache/value")
            assert stack("exec", "-T", "reader", "cat", "/cache/value") == "first"
            stack("exec", "-T", "reader", "sh", "-ec", "! touch /cache/write")
            config = home / "compose.yaml"
            config.write_text(config.read_text().replace("[db:ro]", f"[container:{project}-db-2:ro]"))
            stack("up", "-d", "--scale", "db=2")
            assert stack("exec", "-T", "reader", "cat", "/cache/value") == "second"
            stack("exec", "-T", "reader", "sh", "-ec", "! touch /cache/write")
        finally:
            stack("down", "-v")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory, socket.socket(socket.AF_UNIX) as listener:
        home = Path(directory)
        listener.bind(str(home / "sock"))
        listener.settimeout(5)
        listener.listen()
        exercise(Path(sys.argv[1]).resolve(), home, listener)
        image_defaults(Path(sys.argv[1]).resolve(), home, listener)
    print("Compose external volume preflight, creation and cleanup passed")
    if len(sys.argv) == 3:
        runtime(Path(sys.argv[1]).resolve(), Path(sys.argv[2]))
