"""Show upstream changes independently of Wick's current support policy."""
import argparse
import json
import subprocess

from catalog import fields
from refresh import OUTPUTS, ROOT


def entries(key, data):
    if key == "engine":
        for name, row in data["operations"].items():
            yield "operation " + name, (row["method"], row["path"])
        data = data["definitions"]
    if key in ("engine", "schema"):
        for path, spec in fields(data):
            yield "field " + path, spec
        return
    if key == "buildx":
        for attr in data["targets"]:
            yield "target " + attr, None
        data = data["commands"]
    for path, row in data.items():
        if isinstance(row, list):  # Original Buildx help snapshot.
            path = "docker buildx " + path
            row = {"flags": dict.fromkeys(row)}
        yield "command " + path, (row.get("use"), row.get("aliases"), row.get("hidden"))
        for name, flag in row["flags"].items():
            yield f"flag {path} --{name}", flag


def changes(key, before, after):
    old, new = dict(entries(key, before)), dict(entries(key, after))
    for name in sorted(old.keys() | new.keys()):
        if name not in old:
            yield "+ " + name
        elif name not in new:
            yield "- " + name
        elif old[name] != new[name]:
            yield "~ " + name


def report(base):
    lines = []
    for key, path in OUTPUTS.items():
        previous = subprocess.check_output(["git", "show", f"{base}:{path.relative_to(ROOT)}"], cwd=ROOT)
        if previous == path.read_bytes():
            continue
        rows = list(changes(key, json.loads(previous), json.loads(path.read_bytes())))
        lines += [f"{key} ({len(rows)} inventory changes)", *rows]
    return "\n".join(lines) or "No inventory changes."


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", default="HEAD", nargs="?")
    args = parser.parse_args()
    base = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                                    args.base + "^{commit}"], text=True).strip()
    print(report(base))
