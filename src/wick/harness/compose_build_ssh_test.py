"""Check Compose SSH agent grants offline and through a disposable managed builder."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


PROBE = r'''
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <string.h>
#include <sys/stat.h>

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    if (!strcmp(argv[1], "hold")) { sleep(300); return 0; }
    if (!strcmp(argv[1], "absent")) return access("/agent", F_OK) == 0;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un addr = { .sun_family = AF_UNIX, .sun_path = "/agent" };
    unsigned char request[] = {0, 0, 0, 1, 11}, response[9];
    if (fd < 0 || connect(fd, (struct sockaddr *)&addr, sizeof(addr))) return 2;
    if (write(fd, request, sizeof(request)) != sizeof(request)) return 3;
    for (size_t n = 0; n < sizeof(response);) {
        ssize_t received = read(fd, response + n, sizeof(response) - n);
        if (received <= 0) return 4;
        n += received;
    }
    close(fd);
    // SSH_AGENT_IDENTITIES_ANSWER with at least one identity.
    return response[4] != 12 || response[5] + response[6] + response[7] + response[8] == 0;
}
'''


def run(wick, root, offline):
    env = dict(PATH=os.environ["PATH"], HOME=str(root))
    project = root / "project"
    project.mkdir()
    config = project / "compose.yaml"
    (project / "Dockerfile").write_text(
        'FROM scratch\nCOPY probe /probe\n'
        'RUN --mount=type=ssh,required=true,target=/agent ["/probe","agent"]\n'
        'RUN ["/probe","absent"]\nCMD ["/probe","hold"]\n')
    (project / "Sibling").write_text(
        'FROM scratch\nCOPY probe /probe\n'
        'RUN --mount=type=ssh,target=/agent ["/probe","absent"]\n'
        'CMD ["/probe","hold"]\n')
    config.write_text("""name: ssh-probe
services:
  app:
    build:
      context: .
      ssh: [default=./missing, named=./other]
  sibling:
    build:
      context: .
      dockerfile: Sibling
""")

    def invoke(*args, fail=False):
        result = subprocess.run([wick, *args], cwd=project, env=env,
                                capture_output=True, text=True, timeout=180)
        assert (result.returncode != 0) == fail and result.returncode >= 0, result
        return result.stdout

    def compose(*args, **kwargs):
        return invoke("compose", *args, **kwargs)

    def targets(*args):
        document = json.loads(compose("build", "--print", *args))
        return list(document["target"].values())

    assert "--ssh" in compose("build", "--help")
    assert "--set" in invoke("buildx", "f", "--help")
    app, sibling = targets()
    assert app["ssh"] == [f"default={project}/missing", f"named={project}/other"]
    assert "ssh" not in sibling
    app, sibling = targets("--ssh", "wrong", "--ssh=default")
    assert app["ssh"][-1] == "default" and sibling["ssh"] == ["default"]
    app, = targets("app", "--ssh=named=relative.sock")
    assert app["ssh"][-1] == "named=relative.sock"
    assert targets("--ssh=", "sibling")[0]["ssh"] == ["default"]
    compose("build", "--ssh", "invalid", "app", fail=True)
    compose("build", "--ssh", fail=True)
    compose("--dry-run", "build", "--ssh=default", "app")
    assert not (root / ".wick").exists()

    bake = project / "bake.json"
    bake.write_text(json.dumps({"target": {"default": {"ssh": ["default=/missing"]}}}))
    for command in ("bake", "f"):
        target = json.loads(invoke("buildx", command, "-f", str(bake), "--print", "--set",
                                   "default.ssh=default=relative.sock"))["target"]["default"]
        assert target["ssh"] == ["default=relative.sock"]
    if offline:
        return

    # Use a synthetic key and a fresh agent. No host agent or user key is shared.
    source = root / "probe.c"
    source.write_text(PROBE)
    subprocess.run(["zig", "cc", "-target", "aarch64-linux-musl", "-static", "-O2",
                    str(source), "-o", str(project / "probe")], check=True)
    key = root / "key"
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)],
                   env=env, check=True)
    socket = root / "agent"
    env["SSH_AUTH_SOCK"] = str(socket)
    with subprocess.Popen(["ssh-agent", "-D", "-a", str(socket)], env=env,
                          stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) as agent:
        try:
            for _ in range(100):
                if socket.exists():
                    break
                if agent.poll() is not None:
                    raise RuntimeError(agent.stderr.read().decode(errors="replace"))
                time.sleep(0.05)
            assert socket.exists(), "SSH agent did not create its disposable socket"
            subprocess.run(["ssh-add", str(key)], env=env, check=True)
            # A superseded invalid path must never be opened. A named grant is
            # exclusive to its selected service, even on startup builds.
            config.write_text(config.read_text().replace(", named=./other", ""))
            compose("build", "app", fail=True)
            compose("build", "--ssh=default", "app")
            dockerfile = project / "Dockerfile"
            sibling_recipe = project / "Sibling"
            original_recipe = dockerfile.read_text()
            original_sibling = sibling_recipe.read_text()
            original_config = config.read_text()
            dockerfile.write_text(original_recipe.replace("type=ssh,", "type=ssh,id=named,"))
            sibling_recipe.write_text(original_sibling.replace("type=ssh,", "type=ssh,id=named,"))
            config.write_text(original_config.replace("ssh: [default=./missing]", "ssh: []"))
            compose("build", "--no-cache", "app", fail=True)
            compose("build", "--no-cache", "--ssh=named=../agent", "app")
            config.write_text(original_config.replace("default=./missing", "named=../agent"))
            compose("build", "--no-cache")
            dockerfile.write_text(original_recipe)
            sibling_recipe.write_text(original_sibling)
            config.write_text(original_config.replace("default=./missing", "default"))
            compose("build", "--no-cache")
            for name in ("app", "sibling"):
                invoke("image", "inspect", f"ssh-probe-{name}")
            compose("up", "--build", "-d")
            assert compose("up", "-d").count("keep ") == 2
            compose("exec", "-T", "app", "/probe", "absent")
            compose("down")
            for command in (("build",), ("image", "build"), ("builder", "build"),
                            ("buildx", "build"), ("buildx", "b")):
                invoke(*command, "--no-cache", "--ssh=default=/missing",
                       "--ssh", f"default={socket}", "--load", "-t", "ssh-probe-direct", ".")
                invoke("image", "inspect", "ssh-probe-direct")
            for command in ("bake", "f"):
                bake.write_text(json.dumps({"target": {"default": {
                    "ssh": [{"id": "default", "paths": [str(socket)]}],
                    "tags": ["ssh-probe-bake"]}}}))
                invoke("buildx", command, "-f", str(bake), "--no-cache", "--load")
                invoke("image", "inspect", "ssh-probe-bake")
        finally:
            try:
                invoke("engine", "stop")
            finally:
                agent.terminate()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wick", type=lambda value: str(Path(value).resolve()))
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        run(args.wick, Path(directory), args.offline)
