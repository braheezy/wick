"""Update only the stable Wick source and bottle in the tap's formula."""
import base64
import json
from pathlib import Path
import re
import sys


def render(source, tag, revision, asset=None, digest=None):
    if not re.fullmatch(r"v\d+\.\d+\.\d+(-[A-Za-z0-9.-]+)?", tag, re.ASCII):
        raise ValueError("Invalid version tag")
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("Invalid commit")
    version = tag[1:]
    url = "https://github.com/braheezy/wick"
    # The initial 0.0.0 source pins a commit before the first tag.
    head = f'  license "Apache-2.0"\n  head "{url}.git", branch: "main"'
    if source.count(head) != 1:
        raise ValueError("Unexpected Wick formula")
    before, _ = source.split(head)
    stable = re.compile(
        rf'^  url "{re.escape(url)}\.git"(?:, tag: "v(\d+\.\d+\.\d+)")?, revision: "[0-9a-f]{{40}}"\n'
        r'  version "(\d+\.\d+\.\d+)"\n(?:\n  bottle do\n.*?^  end\n\n)?\Z', re.M | re.S
    )
    match = stable.search(before)
    if not match:
        raise ValueError("Expected a pinned stable Wick source")
    if (match[1] or "0.0.0") != match[2]:
        raise ValueError("Unexpected tap version")
    if tuple(map(int, version.split("-")[0].split("."))) < tuple(map(int, match[2].split("."))):
        raise ValueError("Refusing to downgrade the tap")
    before = before[:match.start()]
    if re.search(r"^  (url|version|bottle) ", before, re.M):
        raise ValueError("Unexpected stable source in Formula/wick.rb")
    replacement = f'  url "{url}.git", tag: "{tag}", revision: "{revision}"\n  version "{version}"'
    if asset is not None:
        bottle = re.fullmatch(rf'wick-{re.escape(version)}\.(arm64_[a-z_]+)\.bottle\.tar\.gz', asset)
        if not bottle or not re.fullmatch(r'[0-9a-f]{64}', digest):
            raise ValueError("Unexpected bottle name or SHA-256")
        replacement += f'''

  bottle do
    root_url "{url}/releases/download/{tag}"
    sha256 {bottle[1]}: "{digest}"
  end
'''
    # The tagged source owns the matching runtime layout and kernel pins.
    here = Path(__file__).resolve().parent
    runtime = (here / "runtime.rb").read_text()
    for name in ("stream", "builder"):
        pin = here.parents[1] / "guest/kernel" / (name + ".sha256")
        runtime = runtime.replace(f"@{name.upper()}@", pin.read_text().split()[0])
    runtime = runtime.replace("@ASSETS@", f"{url}/releases/download/{tag}")
    return before + replacement + "\n" + head + "\n" + runtime


def publish(tag, revision):
    release = json.loads(Path("release.json").read_text())
    if release["tag_name"] != tag or release["draft"] or release["prerelease"] or "-" in tag:
        raise ValueError("Expected a published stable release")
    # GitHub supplies the digest. Never execute the bottle or downloaded Ruby here.
    asset, = [a for a in release["assets"] if a["name"].endswith(".bottle.tar.gz")]
    algorithm, digest = asset["digest"].split(":")
    if algorithm != "sha256":
        raise ValueError("Missing GitHub SHA-256 digest")
    tap = json.loads(Path("tap.json").read_text())
    original = base64.b64decode(tap["content"]).decode()
    updated = render(original, tag, revision, asset["name"], digest)
    if updated != original:
        # The Contents API rejects the write if the formula changed in the meantime.
        Path("update.json").write_text(json.dumps({
            "branch": "main",
            "message": f"Update wick to {tag}",
            "sha": tap["sha"],
            "content": base64.b64encode(updated.encode()).decode(),
        }))


if __name__ == "__main__":
    mode, *args = sys.argv[1:]
    if mode == "build":
        sys.stdout.write(render(Path("original.rb").read_text(), *args))
    elif mode == "publish":
        publish(*args)
    else:
        raise ValueError(mode)
