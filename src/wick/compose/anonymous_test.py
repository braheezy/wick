"""Exercise anonymous mounts in a disposable Wick engine with a project export."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile


def exercise(root, engine, wick):
    project = root / "project"
    project.mkdir()
    nested = project / "node_modules"
    nested.mkdir()
    env = dict(HOME=str(root), PATH=os.environ["PATH"], TERM="dumb",
               DOCKER_HOST=f"unix://{root}/.wick/docker.sock")

    def run(binary, *args):
        return subprocess.check_output([binary, *args], cwd=project, env=env,
                                       text=True, timeout=90)

    def compose(*args):
        return run(wick, "compose", "-p", "demo", *args)

    def up(*flags):
        compose("up", "-d", "-t", "0", "--scale", "web=2", *flags)

    def execute(index, script):
        return compose("exec", "-T", "--index", str(index), "web", "sh", "-ec", script).strip()

    file = project / "compose.yaml"
    file.write_text("""services:
  web:
    image: alpine
    command: sleep 300
    volumes:
      - .:/app:ro
      - /app/node_modules
      - type: volume
        target: /cache
      - data:/shared
volumes:
  data: {}
""")
    run(engine, "engine", "start", "--project-ro", str(project))
    try:
        run(wick, "pull", "alpine")
        assert compose("config", "--volumes").strip() == "data"
        up()
        for index in (1, 2):
            execute(index, f"echo {index} >/app/node_modules/id; echo cache{index} >/cache/id")
        execute(1, "echo ok >/shared/id")
        assert not (nested / "id").exists()
        up()
        compose("stop", "-t", "0")
        for flags in ((), ("--force-recreate",)):
            if flags:
                # Reordering must not exchange the two private directories.
                content = file.read_text().replace("      - /app/node_modules\n", "")
                file.write_text(content.replace("      - data:/shared",
                                                "      - data:/shared\n      - /app/node_modules"))
            up(*flags)
            for index in (1, 2):
                assert execute(index, "cat /app/node_modules/id /cache/id /shared/id") == (
                    f"{index}\ncache{index}\nok")
        up("--force-recreate", "-V")
        for index in (1, 2):
            execute(index, "test ! -e /app/node_modules/id; test ! -e /cache/id")
        execute(1, "touch /cache/id")
        compose("down", "-t", "0")
        up()
        assert execute(1, "test ! -e /cache/id; cat /shared/id") == "ok"
        before = run(wick, "volume", "ls")
        compose("run", "--rm", "-T", "--no-deps", "web", "touch", "/cache/job")
        assert run(wick, "volume", "ls") == before
        # Editing startup-only fields must not lock operators out of a live stack.
        file.write_text(file.read_text().replace("    image: alpine", """    image: alpine
    container_name: edited
    ports: ["5000:5000/udp"]
    privileged: true"""))
        assert "demo-web-1" in compose("ps")
        compose("logs", "web")
        assert execute(1, "cat /shared/id") == "ok"
        preview = compose("down", "--dry-run", "--volumes")
        assert preview.count("remove volume anon") == 4, preview
        assert preview.count("remove volume demo_data") == 1, preview
        assert run(wick, "volume", "ls") == before
        assert execute(1, "cat /shared/id") == "ok"
        compose("down", "-v", "-t", "0")
        after = run(wick, "volume", "ls")
        assert "demo_data" not in after and "anon" in after, after
        for line in preview.splitlines():
            if line.startswith("remove volume "):
                assert line.split()[-1] not in after
        assert nested.is_dir()
        compose("down", "--volumes")
        file.write_text("""services:
  one:
    image: alpine
    command: sleep 300
    volumes: [data:/data]
  two:
    image: alpine
    command: sleep 300
    volumes: [data:/data, other:/other]
volumes:
  data: {}
  other: {}
""")
        compose("up", "-d")
        compose("exec", "-T", "two", "touch", "/data/marker")
        preview = compose("down", "--dry-run", "-v", "one")
        assert "demo_other" not in preview, preview
        assert "keep volume demo_data" in compose("down", "-t0", "--volumes", "one")
        compose("exec", "-T", "two", "test", "-f", "/data/marker")
        compose("down", "-t0")
        assert "demo_data" in run(wick, "volume", "ls")
        compose("down", "-v")
        assert "demo_" not in run(wick, "volume", "ls")
        # Image defaults go through the same per-replica reuse and renewal
        # path even when the service has no volumes section.
        file.write_text("""services:
  web:
    image: demo-image-volumes:local
    build:
      context: .
      dockerfile_inline: |
        FROM alpine
        LABEL org.example.version="1.2" tier="image" com.docker.compose.service="forged"
        VOLUME ["/cache"]
    labels:
      tier: service
    command: sleep 300
""")
        compose("build", "web")
        up("--no-build")
        rows = compose("ps", "--format", '{{.Label "org.example.version"}} {{.Label "tier"}} {{.Label "com.docker.compose.service"}}')
        assert rows.splitlines() == ["1.2 service web"] * 2, rows
        for index in (1, 2):
            execute(index, f"echo {index} >/cache/id")
        up("--no-build", "--force-recreate")
        for index in (1, 2):
            assert execute(index, "cat /cache/id") == str(index)
        up("--no-build", "--force-recreate", "--renew-anon-volumes")
        for index in (1, 2):
            execute(index, "test ! -e /cache/id")
        assert compose("down", "--dry-run", "-v").count("remove volume anon") == 2
        compose("down", "-v", "-t0")
    finally:
        run(engine, "engine", "stop")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wick", default="zig-out/bin/wick")
    parser.add_argument("--engine", default="/opt/homebrew/bin/wick")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(directory), Path(args.engine).resolve(), Path(args.wick).resolve())
    print("Compose anonymous volume checks passed")
