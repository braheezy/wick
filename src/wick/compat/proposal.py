"""Import only snapshot data from an isolated runner. Never execute candidate code here."""
import hashlib
import json
from pathlib import Path
import sys

from diff import report
from refresh import OUTPUTS, HERE, PINS


def import_data(directory):
    files = {}
    for dest in [HERE / "pins.json", *OUTPUTS.values()]:
        source = directory / dest.relative_to(HERE.parent)
        if not source.resolve().is_relative_to(directory.resolve()) or source.stat().st_size > 32 << 20:
            raise ValueError(source)
        files[dest] = source.read_bytes()
        json.loads(files[dest])
    proposed = json.loads(files[HERE / "pins.json"])
    if proposed.keys() != PINS.keys():
        raise ValueError("Unexpected pin set")
    for key, path in OUTPUTS.items():
        digest = "sha256" if key == "schema" else "snapshot"
        if hashlib.sha256(files[path]).hexdigest() != proposed[key][digest]:
            raise ValueError(f"Bad snapshot for {key}")
    for dest, raw in files.items():
        dest.write_bytes(raw)
    return proposed


if __name__ == "__main__":
    pins = import_data(Path(sys.argv[1]))
    for name, old in PINS.items():
        if old != pins[name]:
            print(f"- {name} {old['version']} → {pins[name]['version']}")
    print("""
Review the proposed source hashes and licenses before running the extractors.
Follow agents/CLI.md to classify new fields, refresh Compose evidence if needed,
run `task compat:update` and `zig build wick-quality`. No support credit is automatic.

Run `task compat:diff BASE=origin/main` for the full inventory diff.

```text""")
    print("\n".join(report("HEAD").splitlines()[:80]))
    print("```")
