"""Opt-in live DNS/egress check. Requires an idle Wick engine and cached Alpine image."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

wick, image = sys.argv[1:]
domain = "launchermeta.mojang.com"
url = f"https://{domain}/mc/game/version_manifest_v2.json"
with tempfile.TemporaryDirectory() as directory:
    project = "dnscheck" + Path(directory).name[-6:].replace("_", "x")

    def run(*args):
        result = subprocess.run([wick, *args], cwd=directory, timeout=45,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(result.stdout, flush=True)
        if result.returncode:
            raise RuntimeError((args, result.returncode))
        return result.stdout

    def compose(*args):
        return run("compose", "-p", project, *args)

    def probe(*prefix):
        answer = run(*prefix, "nslookup", domain)
        assert domain in answer
        run(*prefix, "wget", "-T", "12", "-O", "/dev/null", url)

    # Use an explicit entrypoint to avoid invoking any image setup scripts.
    spec = {"image": image, "entrypoint": ["/bin/sleep", "180"]}
    Path(directory, "compose.yaml").write_text(
        "services:\n  peer: " + json.dumps(spec) + "\n  client: " + json.dumps(spec) + "\n")
    try:
        compose("up", "-d")
        compose("ps")
        client = project + "-client-1"
        run("exec", client, "cat", "/etc/resolv.conf")
        assert "Address: 10.74." in run("exec", client, "nslookup", "peer")
        probe("exec", client)
        if image.startswith("itzg/minecraft-server:"):
            run("exec", client, "mc-image-helper", "resolve-minecraft-version", "LATEST")
        run("exec", client, "sh", "-ec", 'jobs=""; i=0; while [ $i -lt 8 ]; do '
            f'nslookup {domain} >/dev/null & jobs="$jobs $!"; i=$((i+1)); done; '
            'for pid in $jobs; do wait "$pid"; done')
        assert "Address: 10.74." in run("exec", client, "nslookup", "peer")
    finally:
        compose("down", "-t", "0")
    probe("run", "--rm", "--entrypoint", "/bin/sh", image, "-c", 'exec "$@"', "probe")
    run("run", "--rm", "--network", "none", "--entrypoint", "/bin/sh", image,
        "-ec", "if nslookup " + domain + " 10.73.0.3; then exit 1; fi")
