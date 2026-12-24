"""Run Docker's public examples against the installed Wick Docker context."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

REV = "2fee7d3e736cd8a6576bdbc8ac8b85508b5f5959"
SHA = "d36aee5857e39502a4ae7c65ace7c98d64c229ea21b76e0e114cce9dc29d4894"
APPS = {
    "wordpress-mysql": {80: (18080, "/", "wp-admin/install.php|WordPress")},
    "prometheus-grafana": {9090: (19090, "/-/ready", "Ready"),
                           3000: (13000, "/api/health", r'"database"\s*:\s*"ok"')},
    "fastapi": {8000: (18001, "/", r'"message"\s*:\s*"OK"')},
    "flask-redis": {8000: (18002, "/", "viewed [0-9]+ time"), 6379: (16379, "", "")},
    "nginx-golang-postgres": {80: (18003, "/", "Blog post #4")},
}


def archive(root):
    path = root / (REV + ".tar.gz")
    if not path.exists():
        url = "https://codeload.github.com/docker/awesome-compose/tar.gz/" + REV
        subprocess.run(["curl", "-fsSL", "--max-time", "90", url, "-o", path], check=True)
    if hashlib.sha256(path.read_bytes()).hexdigest() != SHA:
        raise ValueError(f"Invalid download, remove {path} and retry")
    return path


def probe(port, route, pattern):
    url = f"http://127.0.0.1:{port}{route}"
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        reply = subprocess.run(["curl", "--noproxy", "*", "-fs", "--max-time", "3", url],
                               stdout=subprocess.PIPE)
        if not reply.returncode and re.search(pattern, reply.stdout.decode(errors="replace")):
            print("OK", url)
            return
        time.sleep(2)
    raise RuntimeError(f"{url} did not return {pattern}")


def run(app, source, root, config_only):
    work = Path(tempfile.mkdtemp(prefix=app + "-", dir=root))
    print(app, work, flush=True)
    subprocess.run(["tar", "-xzf", source, "-C", work, "--strip-components=2",
                    f"awesome-compose-{REV}/{app}"], check=True)
    file = work / "compose.yaml"
    yaml = file.read_text()
    for port, (local, _, _) in APPS[app].items():
        yaml = yaml.replace(f"{port}:{port}", f"127.0.0.1:{local}:{port}")
    file.write_text(yaml)
    cli = ["docker"] if config_only else ["docker", "--context", "wick"]
    cmd = cli + ["compose", "-p", "wt-" + work.name, "-f", str(file)]
    with (root / (work.name + ".log")).open("w") as log:
        def compose(*args, timeout=60):
            print("+", *cmd, *args, file=log, flush=True)
            result = subprocess.run([*cmd, *args], cwd=work, timeout=timeout,
                                    stdout=subprocess.PIPE, stderr=log)
            log.write(result.stdout.decode(errors="replace"))
            log.flush()
            result.check_returncode()
            return result.stdout

        services = json.loads(compose("config", "--format", "json"))["services"]
        ports = [p for s in services.values() for p in s.get("ports", [])]
        if len(ports) != len(APPS[app]) or any(p.get("host_ip") != "127.0.0.1" for p in ports):
            raise ValueError("Unexpected port publication")
        if config_only:
            return
        try:
            compose("up", "-d", timeout=900)
            for local, route, pattern in APPS[app].values():
                if route:
                    probe(local, route, pattern)
            compose("up", "-d", timeout=300)
            running = compose("ps", "--services", "--status", "running").decode().split()
            if set(running) != set(services):
                raise RuntimeError(f"Running {running}, expected {list(services)}")
        finally:
            try:
                compose("logs", "--tail", "100")
            finally:
                compose("down", "-v", timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", choices=["all", *APPS])
    parser.add_argument("--config-only", action="store_true")
    args = parser.parse_args()
    if not args.config_only and os.getuid() != int(subprocess.check_output(["id", "-u", "wicktest"])):
        parser.error("Run live tests as wicktest")
    root = Path.home() / "wick-apps"
    root.mkdir(mode=0o700, exist_ok=True)
    source = archive(root)
    failed = False
    for app in APPS if args.app == "all" else [args.app]:
        try:
            run(app, source, root, args.config_only)
            print("PASS", app)
        except (subprocess.SubprocessError, RuntimeError, ValueError, OSError) as error:
            print("FAIL", app, error, flush=True)
            failed = True
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
