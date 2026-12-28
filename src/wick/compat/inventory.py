"""Offline inventory of Docker and Compose and Wick's top-level routes."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import shutil
import subprocess
import tempfile

sys.dont_write_bytecode = True
from handlers import COMPOSE, DOCKER, REDIRECT

from pins import HERE, PINS


def extract(archive, compose, buildx=False, warm=False):
    key = "buildx" if buildx else "compose" if compose else "docker"
    if hashlib.sha256(archive.read_bytes()).hexdigest() != PINS[key]["sha256"]:
        raise SystemExit("Archive does not match pinned source for selected CLI")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "source"
        root.mkdir()
        subprocess.run(["tar", "-xzf", archive, "--strip-components=1"],
                       cwd=root, check=True)
        env = {"PATH": os.environ["PATH"], "HOME": tmp, "TMPDIR": tmp,
               "GOCACHE": str(root / "cache"), "GOPROXY": "off",
               "GOTOOLCHAIN": "local"}
        if buildx:
            shutil.copy(HERE / "buildx_main.go", root)
            shutil.copy(HERE / "snapshot.go", root)
            build = ["go", "build", "-mod=vendor", "-o", "extract",
                     "buildx_main.go", "snapshot.go"]
            run = ["./extract"]
        elif compose:
            env["GOMODCACHE"] = subprocess.check_output(
                ["go", "env", "GOMODCACHE"], text=True).strip()
            shutil.copy(HERE / "compose/main.go", root)
            shutil.copy(HERE / "snapshot.go", root)
            build = ["go", "build", "-mod=readonly", "-o", "extract",
                     "main.go", "snapshot.go"]
            run = ["./extract"]
            if warm:
                subprocess.run(build, cwd=root, check=True,
                               env=dict(env, GOPROXY="https://proxy.golang.org"))
        else:
            for name in ("snapshot.go", "snapshot_test.go"):
                shutil.copy(HERE / name, root / "cmd/docker")
            shutil.copy(root / "vendor.mod", root / "go.mod")
            build = ["go", "test", "-mod=vendor", "-c", "-o", "extract",
                     "./cmd/docker"]
            run = ["./extract", "-test.run", "^TestWickSnapshot$"]
        subprocess.run(build, cwd=root, check=True, env=env)
        subprocess.run(run, cwd=root, check=True, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, env={"HOME": "/wick-snapshot"})
        return json.loads((root / "commands.json").read_text())


def report(data, prefix, compose):
    roots = {key.split()[-1] for key in data if key.count(" ") == prefix.count(" ") + 1}
    flags = sum(len(row["flags"]) for row in data.values())
    aliases = sum(len(row["aliases"] or []) for row in data.values())
    registry = COMPOSE if compose else DOCKER.keys() | REDIRECT.keys()
    routed = {name.split()[0] for name in registry}
    print(f"{len(data)-1} command paths, {flags} local flag declarations "
          f"(including globals), {aliases} aliases")
    print(f"{len(roots & routed)}/{len(roots)} canonical top-level names routed")
    print("No matching route for", " ".join(sorted(roots - routed)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compose", action="store_true", help="Inspect Docker Compose")
    parser.add_argument("--archive", type=Path, help="Compare with pinned source")
    parser.add_argument("--write", action="store_true", help="Replace snapshot")
    parser.add_argument("--command", help="Show local metadata, e.g. 'container ls'")
    args = parser.parse_args()
    prefix = "docker compose" if args.compose else "docker"
    snapshot = (HERE / "compose" if args.compose else HERE) / "commands.json"
    if args.write and not args.archive:
        parser.error("--write requires --archive")
    if args.archive:
        data = extract(args.archive.resolve(), args.compose)
        encoded = json.dumps(data, sort_keys=True, indent=2) + "\n"
        if args.write:
            snapshot.write_text(encoded)
        elif encoded != snapshot.read_text():
            raise SystemExit("Docker CLI snapshot drift")
    data = json.loads(snapshot.read_text())
    if args.command:
        key = prefix + " " + args.command
        if key not in data:
            parser.error("Expected canonical built-in command path")
        print(json.dumps(data[key], indent=2))
    else:
        report(data, prefix, args.compose)


if __name__ == "__main__":
    main()
