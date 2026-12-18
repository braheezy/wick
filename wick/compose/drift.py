"""Read-only upstream schema comparison. Never update the build pin implicitly."""

import difflib
import hashlib
import json
from pathlib import Path
import subprocess
import sys

repo = "https://github.com/compose-spec/compose-spec.git"
revision = subprocess.check_output(
    ["git", "ls-remote", repo, "HEAD"], timeout=30, text=True
).split()[0]
url = f"https://raw.githubusercontent.com/compose-spec/compose-spec/{revision}/schema/compose-spec.json"
latest = subprocess.check_output(["curl", "-fsSL", "--max-time", "30", url])
pinned = Path(__file__).with_name("compose-spec.json").read_bytes()
print(url, hashlib.sha256(latest).hexdigest())
if latest != pinned:
    def canonical(data):
        return json.dumps(json.loads(data), indent=2, sort_keys=True).splitlines()

    for line in difflib.unified_diff(canonical(pinned), canonical(latest), "pinned", revision):
        print(line)
    sys.exit("Compose schema changed. Review upstream before updating the pin.")
