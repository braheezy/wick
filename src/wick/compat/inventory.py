"""Offline inventory of Docker built-ins and Wick's top-level routes."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SNAPSHOT = HERE / "commands.json"
SHA256 = "484b866122bdd9a6487cba611b1dc8cd0fa1f5103555ea6fcfd313f3350b486b"


def extract(archive):
    if hashlib.sha256(archive.read_bytes()).hexdigest() != SHA256:
        raise SystemExit("Expected docker/cli v29.10.2 source archive")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "source"
        root.mkdir()
        subprocess.run(["tar", "-xzf", archive, "--strip-components=1"],
                       cwd=root, check=True)
        shutil.copy(HERE / "snapshot_test.go", root / "cmd/docker")
        shutil.copy(root / "vendor.mod", root / "go.mod")
        subprocess.run(["go", "test", "-mod=vendor", "-c", "-o", "extract",
                        "./cmd/docker"], cwd=root, check=True,
                       env={"PATH": os.environ["PATH"], "HOME": tmp, "TMPDIR": tmp,
                            "GOCACHE": str(root / "cache"), "GOPROXY": "off",
                            "GOTOOLCHAIN": "local"})
        subprocess.run(["./extract", "-test.run", "^TestWickSnapshot$"],
                       cwd=root, check=True, env={"HOME": "/wick-snapshot"})
        return json.loads((root / "commands.json").read_text())


def routes():
    source = (HERE.parent / "runtime/docker.zig").read_text()
    body = source.split("pub const Command = enum {", 1)[1].split("};", 1)[0]
    names = set()
    for item in body.split(","):
        if item.strip():
            name = item.strip().removeprefix('@"').removesuffix('"')
            if not re.fullmatch("[a-z]+", name):
                raise SystemExit("Review Docker route enum parsing")
            names.add(name)
    # Separate branches in client.zig and runtime/docker.zig offline().
    return names | {"build", "context", "login", "logout"}


def report(data):
    roots = {key.split()[1] for key in data if key.count(" ") == 1}
    flags = sum(len(row["flags"]) for row in data.values())
    aliases = sum(len(row["aliases"] or []) for row in data.values())
    routed = routes()
    print(f"{len(data)-1} command paths, {flags} local flag declarations "
          f"(including globals), {aliases} aliases")
    print(f"{len(roots & routed)}/{len(roots)} canonical top-level names routed")
    print("No matching route for", " ".join(sorted(roots - routed)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="Compare with pinned source")
    parser.add_argument("--write", action="store_true", help="Replace snapshot")
    parser.add_argument("--command", help="Show local metadata, e.g. 'container ls'")
    args = parser.parse_args()
    if args.write and not args.archive:
        parser.error("--write requires --archive")
    if args.archive:
        data = extract(args.archive.resolve())
        encoded = json.dumps(data, sort_keys=True, indent=2) + "\n"
        if args.write:
            SNAPSHOT.write_text(encoded)
        elif encoded != SNAPSHOT.read_text():
            raise SystemExit("Docker CLI snapshot drift")
    data = json.loads(SNAPSHOT.read_text())
    if args.command:
        key = "docker " + args.command
        if key not in data:
            parser.error("Expected canonical built-in command path")
        print(json.dumps(data[key], indent=2))
    else:
        report(data)


if __name__ == "__main__":
    main()
