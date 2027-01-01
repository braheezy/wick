"""Propose new source pins. Never run upstream code in the credentialed PR job."""
import argparse
import json
from pathlib import Path
import re
import tempfile

from refresh import REFERENCES, REPOS, download, url
from pins import HERE, PINS, version


def numeric(tag):
    return tuple(map(int, tag.split(".")))


def latest(key, path):
    if key == "engine":
        download("https://docs.docker.com/reference/api/engine/", path)
        versions = re.findall(r"/reference/api/engine/version/v(\d+\.\d+)\b", path.read_text())
        return max(versions, key=numeric)
    if key == "schema":
        download("https://api.github.com/repos/compose-spec/compose-spec/commits?path=schema/compose-spec.json&per_page=1", path)
        tag = json.loads(path.read_text())[0]["sha"]
        if not re.fullmatch("[0-9a-f]{40}", tag):
            raise ValueError(tag)
        return tag
    if key == "docker":  # The CLI publishes tags without GitHub releases.
        download("https://api.github.com/repos/docker/cli/tags?per_page=100", path)
        return max((row["name"][1:] for row in json.loads(path.read_text())
                    if re.fullmatch(r"v\d+\.\d+\.\d+", row["name"])), key=numeric)
    download(f"https://api.github.com/repos/{REPOS[key]}/releases/latest", path)
    tag = json.loads(path.read_text())["tag_name"]
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
        raise ValueError(tag)
    return tag[1:]


def propose(key, directory):
    tag = latest(key, directory / "metadata")
    if key != "schema" and numeric(tag) <= numeric(version(key)):
        return None
    if tag == version(key):
        return None
    digest = download(url(key, tag), directory / key)
    if key == "schema" and digest == PINS[key]["sha256"]:
        return None
    pin = dict(version=tag, sha256=digest)
    for reference, source in REFERENCES.items():
        if key == source:
            pin["darwin_arm64"] = download(url(reference, tag), directory / reference)
    return pin


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write", action="store_true", help="stage candidate pins in a disposable checkout")
    args = parser.parse_args()
    pins = PINS.copy()
    with tempfile.TemporaryDirectory() as tmp:
        for key in PINS:
            pin = propose(key, Path(tmp))
            if pin:
                print(f"{key} {version(key)} -> {pin['version']}")
                pins[key] = pin
    if args.write and pins != PINS:
        (HERE / "pins.json").write_text(json.dumps(pins, indent=2) + "\n")


if __name__ == "__main__":
    main()
