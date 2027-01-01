"""Exercise installed command routing without a VM, registry, or user config."""
import hashlib
import json
import os
import pty
import threading
from pathlib import Path
import subprocess
import sys
import tempfile

BAKE = """
variable "TAG" { default = "dev" }
group "default" { targets = ["web", "deps"] }
target "base" {
  context = "."
  args = { TAG = "${TAG}" }
  secret = ["id=phase_service_token,env=PHASE_SERVICE_TOKEN"]
  cache-from = ["type=registry,ref=example.org/cache"]
  cache-to = ["type=registry,ref=example.org/cache,mode=max"]
}
target "web" {
  inherits = ["base"]
  tags = ["example.org/app:${TAG}"]
}
target "deps" {
  name = "deps-${arch}"
  matrix = { arch = ["amd64", "arm64"] }
  platforms = ["linux/${arch}"]
  output = ["type=cacheonly"]
}
"""

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as home:
    env = dict(HOME=home, PATH=home, TAG="ci", TERM="xterm")

    def run(*args):
        return subprocess.check_output([wick, *args], cwd=home, env=env, text=True)

    status = run("engine", "status")
    assert status.split()[:2] == ["Engine", "stopped"]
    assert "Builder     stopped" in status and f"unix://{home}/.wick/docker.sock" in status
    assert "VM defaults" in status and "Idle timer" in status
    assert not Path(home, ".wick").exists()
    assert "--add-amd64-emulator" in run("engine", "provision", "--help")

    pull = ("compose", "pull", "--preview")
    assert "--preview" not in run("compose", "pull", "--help")
    records = run(*pull)
    assert records == run(*pull, "--progress=auto") == run(*pull, "--progress=plain")
    assert records.count("Pulled ") == 2 and "\033[" not in records
    for mode in ("layer", "layers"):
        invalid = subprocess.run([wick, *pull, f"--progress={mode}"], cwd=home, env=env,
                                 capture_output=True, text=True)
        assert invalid.returncode and not invalid.stdout, invalid
    events = [json.loads(line) for line in run(*pull, "--progress=json").splitlines()]
    completed = [e["name"] for e in events if e["phase"] == "completed"]
    assert len(set(completed)) == 2
    for image in completed:
        samples = [e["transfer"] for e in events if e["name"] == image and e["transfer"]]
        assert samples[-1]["downloaded"] == samples[-1]["total"] > 0
        assert samples[-1]["layer"] == samples[-1]["layers"]
        assert samples[-1]["cached"] > 0

    preview = Path(home) / "preview.yaml"
    preview.write_text("""services:
  app:
    image: nginx:alpine
    environment: {TOKEN: never-render-this}
    ports: ["127.0.0.1:9080:80"]
""")
    config = ("compose", "-f", str(preview), "config")
    for flag in ("-q", "--quiet", "--quiet=true"):
        assert run(*config, flag) == ""
    assert run(*config, "-q", "--quiet=false") == run(*config)
    assert run(*config, "-q", "--format=json") == ""
    assert run(*config, "-q", "--services") == "app\n"
    assert run(*config, "--images", "-q") == "nginx:alpine\n"
    assert run(*config, "-q", "--networks") == "default\n"
    assert run(*config, "-q", "--environment") == ""
    plan = ("compose", "-f", str(preview), "plan", "--offline")
    assert run(*plan) == "pull app\ncreate app\nstart app\n"
    rich = run("--color=always", *plan)
    assert "\033[" in rich and "127.0.0.1:9080" in rich
    assert "\033[" not in run("--color=always", *plan, "--no-color")
    raw = run("--color=always", *plan, "--format=json")
    assert "never-render-this" not in raw and "TOKEN" not in raw
    data = json.loads(raw)
    assert data["offline"] and data["version"] == 1
    assert [step["action"] for step in data["steps"]] == ["pull", "create", "start"]
    assert data["services"][0]["ports"][0]["published"] == "9080"
    preview.write_text("services: {app: {build: .}}")
    pending = json.loads(run(*plan, "--format", "json"))
    assert pending["replan_after_build"] and pending["builds"] == ["app"] and not pending["steps"]
    preview.unlink()
    assert "Common commands" in run()
    assert "\033[1mUsage:" in run("--color=always","--help")
    assert "\033[38;5;141mrun" in run("--color","always","--help")
    assert "\033" not in run("--color=never","--help")
    version = run("compose", "version", "--short").strip()
    assert json.loads(run("compose", "version", "-f", "json")) == {"version": version}
    assert not (Path(home) / ".wick").exists()
    for path in ("compose", "compose watch", "compose version", "compose pull", "compose up", "buildx bake", "buildx imagetools create", "buildx imagetools inspect", "run", "engine config", "engine autostart", "network", "network inspect"):
        page = run(*path.split(), "--help")
        assert "wick " + path in page and "\033" not in page
    for args, topic in (
        (("compose", "-f", "missing.yml", "-p", "up", "down", "-v", "--help"), ("compose", "down")),
        (("compose", "--parallel=invalid", "up", "--bad", "service", "--help"), ("compose", "up")),
        (("engine", "config", "--cpus", "invalid", "--help"), ("engine", "config")),
        (("engine", "provision", "/invalid", "--help"), ("engine", "provision")),
        (("buildx", "imagetools", "create", "-t", "demo", "--help"), ("buildx", "imagetools", "create")),
        (("buildx", "b", "--help"), ("buildx", "build")),
        (("buildx", "f", "--help"), ("buildx", "bake")),
        (("image", "inspect", "secret-image", "--help"), ("image", "inspect")),
        (("context", "inspect", "secret-context", "--help"), ("context", "inspect")),
        (("run", "--rm", "alpine", "echo", "--help"), ("run",)),
        (("ps", "--bad", "--help", "--another"), ("ps",)),
        (("--color=invalid", "compose", "down", "--help"), ("compose", "down")),
    ):
        assert run(*args) == run(*topic, "--help"), args
    assert not (Path(home) / ".wick").exists()
    removed = subprocess.run([wick, "help", "compose", "down"], cwd=home, env=env,
                             capture_output=True, timeout=5)
    assert removed.returncode != 0
    assert not removed.stdout
    assert not (Path(home) / ".wick").exists()
    agent = Path(home) / "Library/LaunchAgents/com.github.braheezy.wick.plist"
    run("engine", "autostart", "on")
    assert b"<string>engine</string><string>start</string>" in agent.read_bytes()
    run("engine", "autostart", "off")
    assert not agent.exists()
    for extra, colored in (({}, True), ({"NO_COLOR": "1"}, False), ({"TERM": "dumb"}, False)):
        master, slave = pty.openpty()
        page = bytearray()
        def drain():
            while True:
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    return
                if not chunk:
                    return
                page.extend(chunk)

        reader = threading.Thread(target=drain)
        reader.start()
        try:
            subprocess.run([wick, "compose", "up", "--help"], env=env | extra,
                           stdout=slave, check=True, timeout=5)
        finally:
            os.close(slave)
            reader.join()
            os.close(master)
        assert b"Global options:" in page
        assert (b"\033[38;5;141m" in page) == colored
    assert "Usage" in run("network", "inspect", "--help")
    Path(home, "watch.yml").write_text("""
name: offline
services:
  app:
    image: alpine
    develop:
      watch: [{action: sync, path: ., target: /srv}]
  other:
    image: alpine
    profiles: [dev]
    develop:
      watch: [{action: restart, path: missing}]
""")
    args = ("compose", "-f", "watch.yml")
    assert run(*args, "watch", "--dry-run").startswith("app sync ")
    assert "app sync" in run(*args, "up", "-w", "--dry-run")
    for flags in (("up", "-w", "-d"), ("watch", "--dry-run", "other")):
        failed = subprocess.run([wick, *args, *flags], cwd=home, env=env, capture_output=True,
                                timeout=5)
        assert failed.returncode != 0, flags
    assert not Path(home, ".wick").exists()
    assert run("context", "show").strip() == "default"
    assert "buildx" in run("buildx", "version")
    Path(home, "docker-bake.hcl").write_text(BAKE)
    targets = json.loads(run("buildx", "bake", "-f", "docker-bake.hcl",
                             "--set", "web.platform=linux/arm64", "--print"))["target"]
    assert targets["web"]["tags"] == ["example.org/app:ci"]
    assert targets["web"]["args"]["TAG"] == "ci"
    assert targets["web"]["platforms"] == ["linux/arm64"]
    assert targets["web"]["secret"][0]["env"] == "PHASE_SERVICE_TOKEN"
    for arch in ("amd64", "arm64"):
        assert targets["deps-" + arch]["platforms"] == ["linux/" + arch]
    assert not Path(home, ".wick").exists()
    run("engine", "config", "--cpus", "4", "--memory", "2G", "--idle-seconds", "0")
    status = run("engine", "status")
    assert "4 vCPU, 2 GiB RAM" in status and "Idle timer  disabled" in status
    assert not Path(home, ".wick/docker.sock").exists()
    bad = Path(home, "invalid.tgz")
    bad.write_bytes(b"invalid")
    disk = Path(home, "cache.ext4")
    result = subprocess.run([wick, "engine", "provision", disk, "--archive", bad],
                            env=env, capture_output=True, timeout=5)
    assert result.returncode and b"InvalidReleaseDigest" in result.stderr, result.stderr
    assert not disk.exists() and not Path(home, "cache.ext4.qemu-x86_64").exists()
    assert run("context", "ls", "--format", "{{.Name}}|{{.Current}}") == "default|true\n"
    assert run("context", "ls", "--format=") == (
        "NAME        DESCRIPTION                               DOCKER ENDPOINT               ERROR\n"
        "default *   Current DOCKER_HOST based configuration   unix:///var/run/docker.sock   \n")
    run("context", "create", "ci")
    assert "ci" in run("context", "ls").splitlines()
    run("context", "create", "alpha", "--description", "Local test",
        "--docker", "host=unix:///tmp/context-alpha.sock")
    run("context", "use", "ci")
    assert run("context", "ls", "--format", "{{.Name}}") == "alpha\nci\ndefault\n"
    rows = [json.loads(line) for line in run("context", "list", "--format=json").splitlines()]
    assert rows == [
        dict(Name="alpha", Current=False, Description="Local test",
             DockerEndpoint="unix:///tmp/context-alpha.sock", Error=""),
        dict(Name="ci", Current=True, Description="",
             DockerEndpoint="unix:///var/run/docker.sock", Error=""),
        dict(Name="default", Current=False, Description="Current DOCKER_HOST based configuration",
             DockerEndpoint="unix:///var/run/docker.sock", Error=""),
    ]
    assert run("context", "ls", "--format", "{{json .}}") == run(
        "context", "ls", "--format=json")
    assert run("context", "list", "--format", r"{{.Name}}\t{{.Current}}") == (
        "alpha\tfalse\nci\ttrue\ndefault\tfalse\n")
    assert run("context", "ls", "--format", r"table {{.Name}}\t{{.DockerEndpoint}}") == (
        "NAME      DOCKER ENDPOINT\nalpha     unix:///tmp/context-alpha.sock\n"
        "ci        unix:///var/run/docker.sock\ndefault   unix:///var/run/docker.sock\n")
    for options in (("--format", "{{.Unknown}}"), ("--format", "{{.Name"),
                    ("--format",), ("--format", "{{.Name}}", "extra"),):
        invalid = subprocess.run([wick, "context", "ls", *options], env=env,
                                 capture_output=True, timeout=5)
        assert invalid.returncode and not invalid.stdout, invalid
    for command in ("ls", "list"):
        for flag in ("-q", "--quiet", "--quiet=true"):
            assert run("context", command, flag) == "alpha\nci\ndefault\n"
        assert run("context", command, "-q", "--quiet=false") == run("context", command)
        assert run("context", command, "-q", "--format", "{{.Current}}") == "alpha\nci\ndefault\n"
    env["DOCKER_CONTEXT"] = "alpha"
    assert run("context", "ls", "--format", "{{.Current}}") == "true\nfalse\nfalse\n"
    del env["DOCKER_CONTEXT"]
    env["DOCKER_HOST"] = "tcp://localhost:1234"
    assert run("context", "ls", "--format", "{{.Current}}|{{.DockerEndpoint}}") == (
        "false|unix:///tmp/context-alpha.sock\nfalse|unix:///var/run/docker.sock\n"
        "true|tcp://localhost:1234\n")
    env["DOCKER_CONTEXT"] = "alpha"
    assert run("context", "ls", "--format", "{{.Current}}") == "false\nfalse\ntrue\n"
    del env["DOCKER_HOST"]
    env["DOCKER_CONTEXT"] = ""
    assert run("context", "ls", "--format", "{{.Current}}") == "false\ntrue\nfalse\n"
    del env["DOCKER_CONTEXT"]
    run("context", "use", "default")
    run("context", "rm", "alpha")
    run("context", "rm", "ci")
    run("context", "create", "ci", "--docker", "host=unix:///tmp/ci.sock",
        "--description", "CI context")
    assert "ci" in run("context", "ls").splitlines()
    inspect = ("context", "inspect")
    name = "{{.Name}}"
    host = "{{.Endpoints.docker.Host}}"
    assert run(*inspect, "-f", name) == "default\n"
    assert run(*inspect, "ci", "--format=" + host) == "unix:///tmp/ci.sock\n"
    assert run(*inspect, "-f" + name, "ci") == "ci\n"
    assert run(*inspect, "-f", host, "ci", "--format", name) == "ci\n"
    assert run(*inspect, "ci", "default", "-f", name + " " + host) == (
        "ci unix:///tmp/ci.sock\ndefault unix:///var/run/docker.sock\n")
    assert run(*inspect, "ci", "-f", "{{.Metadata.Description}}") == "CI context\n"
    raw = json.loads(run(*inspect, "ci"))
    assert json.loads(run(*inspect, "ci", "--format=", "default"))[0:1] == raw
    assert json.loads(run(*inspect, "ci", "--format=json")) == raw
    assert json.loads(run(*inspect, "ci", "-f", "{{json .}}")) == raw[0]
    assert [item["Name"] for item in json.loads(run(*inspect, "default", "ci", "-f", "json"))] == [
        "default", "ci"]
    run("context", "use", "ci")
    assert run(*inspect, "--format", name) == "ci\n"
    assert subprocess.check_output([wick, *inspect, "-f", name], cwd=home,
                                   env=dict(env, DOCKER_CONTEXT="default"), text=True) == "default\n"
    for flags in (("--format",), ("ci", "-f", "{{.Missing}}"),
                  ("ci", "-f", "{{.Name"), ("missing", "-f", name),
                  ("ci", "missing", "-f", name)):
        result = subprocess.run([wick, *inspect, *flags], cwd=home, env=env,
                                capture_output=True, timeout=5)
        assert result.returncode and not result.stdout and result.stderr, result
    run("context", "use", "default")
    run("context", "rm", "ci")
    assert not Path(home, ".wick/docker.sock").exists()
    assert "ci" not in run("context", "ls").splitlines()
    # Context cloning uses Docker's hashed metadata store without an engine.
    def inspect_context(name):
        return json.loads(run("context", "inspect", name))[0]

    def context_path(name):
        digest = hashlib.sha256(name.encode()).hexdigest()
        return Path(home, ".docker", "contexts", "meta", digest, "meta.json")

    run("context", "create", "source", "--description", "original",
        "--docker", "host=unix:///source.sock")
    source = inspect_context("source")
    # Exercise metadata from the Docker CLI's store, including endpoint options.
    source["Endpoints"]["docker"]["SkipTLSVerify"] = True
    source["Metadata"]["Extra"] = {"value": 1}
    context_path("source").write_text(json.dumps(source))
    run("context", "create", "copy", "--from", "source")
    assert inspect_context("copy") == dict(source, Name="copy")
    run("context", "create", "override", "--from=source", "--description", "new")
    override = inspect_context("override")
    assert override == dict(source, Name="override",
                            Metadata=dict(source["Metadata"], Description="new"))
    run("context", "create", "empty-description", "--from=source", "--description=")
    assert inspect_context("empty-description") == dict(source, Name="empty-description")
    run("context", "use", "source")
    run("context", "create", "current-copy", "--from=")
    assert inspect_context("current-copy") == dict(source, Name="current-copy")
    run("context", "create", "default-copy", "--from=default")
    assert inspect_context("default-copy")["Endpoints"]["docker"] == {
        "Host": "unix:///var/run/docker.sock", "SkipTLSVerify": False}
    env["DOCKER_HOST"] = "unix:///other.sock"
    run("context", "create", "host-copy", "--from=")
    assert inspect_context("host-copy")["Endpoints"]["docker"]["Host"] == env["DOCKER_HOST"]
    env["DOCKER_CONTEXT"] = "copy"
    run("context", "create", "env-copy", "--from=")
    assert inspect_context("env-copy") == dict(source, Name="env-copy")
    del env["DOCKER_CONTEXT"], env["DOCKER_HOST"]
    run("context", "create", "explicit-host", "--from=", "--docker", "host=unix:///explicit.sock")
    assert inspect_context("explicit-host")["Endpoints"]["docker"]["Host"] == "unix:///explicit.sock"
    for args in (("missing-copy", "--from", "absent"),
                 ("conflict", "--from=source", "--docker", "host=unix:///other.sock"),
                 ("source", "--from=copy"), ("default", "--from=source"),
                 ("--from=source",), ("missing-value", "--from")):
        failed = subprocess.run([wick, "context", "create", *args], cwd=home, env=env,
                                capture_output=True, timeout=5)
        assert failed.returncode and not failed.stdout, args
        if args[0] != "source":
            assert not context_path(args[0]).exists(), args
    assert inspect_context("source") == source
    assert run("context", "show").strip() == "source"
    # TLS cloning is unsupported. Reject it before publishing destination metadata.
    tls = Path(home, ".docker", "contexts", "tls", context_path("source").parent.name, "docker")
    tls.mkdir(parents=True)
    (tls / "ca.pem").write_text("test fixture")
    failed = subprocess.run([wick, "context", "create", "tls-copy", "--from=source"],
                            cwd=home, env=env, capture_output=True, timeout=5)
    assert failed.returncode and not context_path("tls-copy").exists()
    env["DOCKER_TLS_VERIFY"] = "1"
    failed = subprocess.run([wick, "context", "create", "tls-default", "--from=default"],
                            cwd=home, env=env, capture_output=True, timeout=5)
    assert failed.returncode and not context_path("tls-default").exists()
    del env["DOCKER_TLS_VERIFY"]
    run("context", "use", "default")
    run("context", "rm", "source")
    assert inspect_context("copy") == dict(source, Name="copy")

    # Force removal is local and follows the pinned Docker context store layout.
    docker_config = Path(home, ".docker")
    config_file = docker_config / "config.json"
    config_file.write_text(json.dumps({"credsStore": "fixture", "custom": {"preserve": True}}))
    run("context", "create", "active")
    run("context", "create", "keep")
    run("context", "use", "active")
    active_hash = hashlib.sha256(b"active").hexdigest()
    metadata = docker_config / "contexts" / "meta" / active_hash
    tls = docker_config / "contexts" / "tls" / active_hash
    tls.mkdir(parents=True)
    (tls / "fixture.pem").write_text("fixture")
    (metadata / "extra").write_text("fixture")
    outside = Path(home, "outside")
    outside.mkdir()
    (outside / "preserve").write_text("fixture")
    (tls / "link").symlink_to(outside, target_is_directory=True)

    def context_rm(*args, extra_env=None):
        return subprocess.run([wick, "context", "rm", *args], cwd=home,
                              env=env | (extra_env or {}), capture_output=True,
                              text=True, timeout=5)

    for flags in ((), ("--force=false",), ("-f", "--force=false")):
        denied = context_rm(*flags, "active")
        assert denied.returncode and not denied.stdout, denied
        assert (metadata / "meta.json").exists() and (tls / "fixture.pem").exists()
        assert run("context", "show").strip() == "active"
    assert context_rm("--force").returncode
    assert run("context", "remove", "active", "-f") == "active\n"
    assert not metadata.exists() and not tls.exists()
    assert (outside / "preserve").read_text() == "fixture"
    assert run("context", "show").strip() == "default"
    assert json.loads(config_file.read_text()) == {
        "credsStore": "fixture", "custom": {"preserve": True}
    }
    assert "keep" in run("context", "ls").splitlines()
    assert context_rm("active", "-f=false").returncode
    assert run("context", "rm", "--force=true", "active", "missing") == "active\nmissing\n"

    run("context", "create", "other")
    run("context", "use", "keep")
    result = context_rm("--force", "default", "other")
    assert result.returncode and result.stdout == "other\n", result
    assert run("context", "show").strip() == "keep"
    assert "other" not in run("context", "ls").splitlines()
    run("context", "create", "rm-override")
    result = context_rm("-f", "rm-override", extra_env={"DOCKER_CONTEXT": "rm-override"})
    assert result.returncode == 0 and result.stdout == "rm-override\n", result
    assert run("context", "show").strip() == "default"
    assert run("context", "rm", "keep") == "keep\n"
    # An explicit host takes precedence over the saved context for removal.
    run("context", "create", "host-selected")
    run("context", "use", "host-selected")
    result = context_rm("--force=false", "-f", "host-selected",
                        extra_env={"DOCKER_HOST": "unix:///fixture.sock"})
    assert result.returncode == 0 and result.stdout == "host-selected\n", result
    assert json.loads(config_file.read_text())["currentContext"] == "host-selected"
    run("context", "use", "default")
    assert not Path(home, ".wick/docker.sock").exists()
    Path(home, "test.env").write_text("VALUE=test\n")
    Path(home, "docker-compose.yaml").write_text("""
x-env-files: &env-files
  - test.env
x-web-common: &web-common
  image: alpine
  env_file: *env-files
  entrypoint: ["sh", "-c"]
  command: ["echo hello"]
  extra_hosts: ["test.local:127.0.0.1"]
services:
  db:
    image: alpine
  init:
    image: alpine
  web:
    <<: *web-common
    profiles: [db, cron, search, ld]
    depends_on:
      db:
        condition: service_started
      init:
        condition: service_completed_successfully
    environment:
      SIMPLE: ${ONE:-default}
      NESTED: ${ONE:-${TWO:-default}}
""")
    for name in ("docker-compose.efs.yml", "docker-compose.efs.qa.yml",
                 "docker-compose.platform-override.yml"):
        Path(home, name).write_text("services:\n  web:\n    image: alpine:edge\n")
        data = json.loads(run("compose", "--profile", "db", "-p", "example",
                              "-f", "docker-compose.yaml", "-f", name, "config"))
        web = data["services"]["web"]
        assert web["image"] == "alpine:edge"
        assert web["environment"]["SIMPLE"] == web["environment"]["NESTED"] == "default"
        assert web["environment"]["VALUE"] == "test"
