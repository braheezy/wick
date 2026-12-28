"""Refresh from docker buildx v0.39.1 --help and that tag's bake/bake.go."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

VERSION = "0.39.1"
SHA256 = "4df04d861b4607003757b49b547477dd838697c15447f35bf21cd7cdf099badb"
SNAPSHOT = Path(__file__).with_name("buildx.json")


def docker(*args):
    env = dict(os.environ, BUILDX_EXPERIMENTAL="0", LC_ALL="C", COLUMNS="120")
    return subprocess.check_output(["docker", "buildx", *args], env=env, text=True, timeout=15)


def commands(path=()):
    help_text = docker(*path, "--help")
    flags = re.findall(r"^  (?:-\w, |    )--([\w-]+)\b", help_text, re.M)
    children = []
    for section in help_text.split("\n\n"):
        if section.startswith(("Commands:", "Management Commands:")):
            children.extend(re.findall(r"^  ([a-z][\w-]*)\s+", section, re.M))
    if not children:
        if not path or "Usage:" not in help_text:
            raise ValueError(path)
        yield " ".join(path), sorted(set(flags))
    for child in children:
        yield from commands((*path, child))


def targets(source):
    if hashlib.sha256(source).hexdigest() != SHA256:
        raise ValueError("Expected docker/buildx v" + VERSION + " bake/bake.go")
    body = source.decode().split("type Target struct {", 1)[1].split("\n}", 1)[0]
    # Target.GetEvalContexts and GetName also process matrix and name.
    return sorted(set(re.findall(r'hcl:"([\w-]+),optional"', body)) | {"matrix", "name"})


if __name__ == "__main__":
    if docker("version").split()[1] != "v" + VERSION:
        raise ValueError("Expected Buildx " + VERSION)
    data = dict(version=VERSION, commands=dict(commands()), targets=targets(Path(sys.argv[1]).read_bytes()))
    SNAPSHOT.write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
