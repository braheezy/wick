"""Download reviewed pins and reproduce the compatibility snapshots."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import buildx_snapshot
import engine_snapshot
from inventory import extract
from pins import HERE, PINS, version

ROOT = HERE.parents[2]
REPOS = {"docker": "docker/cli", "compose": "docker/compose", "buildx": "docker/buildx"}
REFERENCES = {"reference": "compose", "buildx-reference": "buildx"}
OUTPUTS = {"docker": HERE / "commands.json", "compose": HERE / "compose/commands.json",
           "buildx": HERE / "buildx.json", "engine": HERE / "engine.json",
           "schema": HERE.parent / "compose/compose-spec.json"}


def url(key, tag):
    if key == "schema":
        return f"https://raw.githubusercontent.com/compose-spec/compose-spec/{tag}/schema/compose-spec.json"
    if key == "engine":
        return f"https://docs.docker.com/reference/api/engine/version/v{tag}.yaml"
    if key == "reference":
        return f"https://github.com/docker/compose/releases/download/v{tag}/docker-compose-darwin-aarch64"
    if key == "buildx-reference":
        return f"https://github.com/docker/buildx/releases/download/v{tag}/buildx-v{tag}.darwin-arm64"
    return f"https://codeload.github.com/{REPOS[key]}/tar.gz/refs/tags/v{tag}"


def download(address, path):
    subprocess.run(["curl", "-fsSL", "--proto", "=https", "--retry", "3", "--max-time", "300",
                    address, "-o", path], check=True)
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fetch(key, directory, cache=None):
    if key in REFERENCES:
        source = REFERENCES[key]
        tag, digest = version(source), PINS[source]["darwin_arm64"]
    else:
        tag, digest = version(key), PINS[key]["sha256"]
    path = directory / key
    if cache and (cache / key).is_file():
        shutil.copyfile(cache / key, path)
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
    else:
        actual = download(url(key, tag), path)
    if actual != digest:
        raise ValueError(f"SHA-256 mismatch for {key} {tag}")
    return path


def snapshots(directory, cache, candidate):
    # A draft only rebuilds changed pins. A local update verifies every source.
    keys = [k for k in OUTPUTS if not candidate or "snapshot" not in PINS[k]]
    sources = {k: fetch(k, directory, cache) for k in keys}
    result = {"schema": sources["schema"].read_bytes()}
    for key in REPOS:
        if key not in sources:
            continue
        print(f"Extracting {key} {version(key)}", flush=True)
        if key == "buildx":
            data = buildx_snapshot.snapshot(sources[key])
        else:
            data = extract(sources[key], key == "compose", warm=not cache)
        result[key] = encode(data)
    if "engine" in sources:
        result["engine"] = encode(engine_snapshot.extract(sources["engine"]))
    return result


def encode(data):
    return (json.dumps(data, sort_keys=True, indent=2) + "\n").encode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path)
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--buildx-reference", type=Path)
    parser.add_argument("--candidate", action="store_true", help="prepare a review-only snapshot PR")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        references = {"reference": args.reference, "buildx-reference": args.buildx_reference}
        if any(references.values()):
            for key, destination in references.items():
                if destination:
                    shutil.copyfile(fetch(key, Path(tmp), args.cache), destination)
                    destination.chmod(0o755)
            return
        result = snapshots(Path(tmp), args.cache, args.candidate)
    for key, raw in result.items():
        if key == "schema":
            continue
        digest = hashlib.sha256(raw).hexdigest()
        if "snapshot" not in PINS[key] and args.candidate:
            PINS[key]["snapshot"] = digest
        if digest != PINS[key]["snapshot"]:
            raise ValueError(f"{key} projection drift")
    if args.candidate:
        (HERE / "pins.json").write_text(json.dumps(PINS, indent=2) + "\n")
    for key in result:
        path = OUTPUTS[key]
        if path.read_bytes() != result[key]:
            path.write_bytes(result[key])
    if not args.candidate:
        subprocess.run([sys.executable, "-B", HERE / "generate.py"], check=True)
        subprocess.run([sys.executable, "-B", HERE / "report.py", "--write"], check=True)


if __name__ == "__main__":
    main()
