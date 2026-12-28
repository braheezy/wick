"""Collect current CLI help for a manual review of the website reference."""
from pathlib import Path
import re
import subprocess
import sys

import build

ROOT = Path(__file__).resolve().parent.parent


def help_text(binary, path):
    return subprocess.check_output([binary, *path, "--help"], text=True, timeout=10)


def children(help_output):
    return re.findall(r"^  ([a-z][a-z-]*)\s{2,}\S", help_output, re.M)


def main(binary):
    topics = build.manual.pages(build.inventory())
    report = [
        "# Review the Wick CLI reference",
        "",
        "Compare site/cli.html, site/reference/ and site/manual.py with the help below. Update missing or changed Wick-specific",
        "commands, options, defaults and examples. Defer shared Docker commands to upstream docs.",
        "Help can omit accepted flags. Check actual parsers and behavior in:",
        "",
        "- src/wick/runtime/local.zig, src/wick/runtime/Settings.zig and src/wick/runtime/autostart.zig",
        "- src/wick/builder/provision.zig and src/wick/runtime/",
        "- src/wick/compat/generate.py (extensions) and src/wick/cli/",
        "- src/wick/compose/cli.zig, src/wick/compose/commands.zig and src/wick/compose/secrets.zig",
        "- src/wick/container/secret_source.zig, src/wick/client.zig",
        "- src/wick/progress/ and src/wick/buildkit/",
        "- agents/CLI.md, QUALITY.md, COMPOSE.md, BUILDER.md and PROGRESS.md",
        "",
        "Check for new extensions in the diff since the last reference update.",
        "",
    ]
    documented = {topic.title for slug, topic in topics.items() if build.source_path(slug)}
    missing = []
    paths = [()]
    for group in ("engine", "docker", "compose", "buildx"):
        parent = help_text(binary, (group,))
        paths.append((group,))
        for child in children(parent):
            path = (group, child)
            paths.append(path)
            if group in ("engine", "docker") and "wick " + " ".join(path) not in documented:
                missing.append("wick " + " ".join(path))
    paths.extend([("run",), ("pull",), ("build",)])
    for path in paths:
        report.extend(["## wick " + " ".join(path), "", "```text",
                       help_text(binary, path).rstrip(), "```", ""])
    if missing:
        report.extend(["## Commands missing from reference", "", *("- " + cmd for cmd in missing), ""])
    destination = ROOT / "zig-out/cli-review/help.md"
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text("\n".join(report))
    print(f"Review {destination} against site/reference/, site/manual.py and the listed source files.")
    if missing:
        print("Missing commands: " + ", ".join(missing))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
