"""Render the small README block, a browsable report and the complete JSON inventory."""
import argparse
import json
from pathlib import Path

from catalog import ROOT, inventory

START = "<!-- wick-compat:start -->"
END = "<!-- wick-compat:end -->"
README = ROOT / "README.md"
DETAIL = ROOT / "agents/COMPAT.md"


def flags(row):
    accepted = len(row["accepted"])
    return f'{accepted} of {accepted + len(row["unsupported"])}'


def summary(data):
    tests = data["config_comparison"]
    up = flags(data["compose"]["commands"]["up"])
    return f"""## Compatibility

Wick targets local development on Apple Silicon. Here’s how it compares
with Docker Compose {tests["reference"]}.

| Check | Result |
| --- | --- |
| Compose project files | {len(tests["projects"])} matched |
| Invalid configurations | {len(tests["rejected"])} rejected by both tools |
| `compose up` flags the parser accepts | {up} |

These checks don’t start containers. [See unsupported options and runtime limits](agents/COMPAT.md)."""


def replace_summary(text, block):
    if text.count(START) != 1 or text.count(END) != 1 or text.index(START) > text.index(END):
        raise ValueError("Expected a single compatibility section in README.md")
    return text.split(START)[0] + START + "\n" + block + "\n" + END + text.split(END)[1]


def names(items, prefix=""):
    return ", ".join(f"`{prefix}{key}`" for key in sorted(items)) or "None"


def fold(title, lines):
    return ["<details>", f"<summary>{title}</summary>", "", *lines, "", "</details>", ""]


def commands(info, label):
    rows = info["commands"]
    table = []
    missing, delegated = [], []
    for path, item in rows.items():
        if item["handler"] == "unsupported" and path != "global":
            missing.append(path)
        elif item["delegated"] or (label == "Docker" and item["handler"] == "build"):
            delegated.append(path)
        else:
            title = "Global flags" if path == "global" else path
            if not item["accepted"] and not item["unsupported"]:
                table += [f"- {title} — no local flags"]
                continue
            table += fold(f'{title} — {flags(item)} flags accepted', [
                "**Accepted**", "", names(item["accepted"], "--"), "",
                "**Unsupported**", "", names(item["unsupported"], "--")])
    table += ["", "**No direct handler**", "", names(missing)]
    if delegated:
        table += ["", "Delegated to Buildx — " + names(delegated)]
    return fold(f'{label} {info["version"]} commands and flags', table)


def group(rows, status):
    return sorted(k for k, v in rows.items() if v == status)


def details(data):
    model = data["model"]
    tests = data["config_comparison"]
    projects = tests["projects"]
    ops = data["engine"]["operations"]
    lines = [
        "# Wick compatibility", "",
        "Start with the command or field your project uses. A parser match means Wick",
        "accepts at least one form. Values, combinations and runtime behavior can still differ.", "",
        "## Compose projects", "",
        "Check the file limits first if a service fails during configuration.",
        "Inspection commands can skip service settings they don’t need.", "",
    ]
    lines += fold("Compose file limits", [
        "These classifications apply to configuration and launch. Partial means",
        "Wick handles some forms. The list of restrictions is not exhaustive.", "",
        *[f"- `{key}` — {text}" for key, text in sorted(model["limitations"].items())], "",
        "**Unsupported project fields**", "", names(group(model["project"], "unsupported")), "",
        "**Ignored project fields**", "", names(group(model["project"], "ignored")), "",
        "**Unsupported service fields**", "", names(group(model["service"], "unsupported")), "",
        "**Partially supported service fields**", "", names(group(model["service"], "partial")),
    ])
    lines += ["## Command reference", "", "Counts include inherited options in each command scope.",
              "Aliases and Wick extensions are excluded. A group can have working subcommands",
              "even when the group itself has no direct handler.", ""]
    lines += fold("Missing compose up flags", [names(data["compose"]["commands"]["up"]["unsupported"], "--")])
    lines += commands(data["compose"], "Compose") + commands(data["docker"], "Docker")
    lines += ["## Engine API 1.52", "",
              "Partial means a handler exists. Unclassified means we haven’t assessed the operation.",
              "The [upstream inventory](../src/wick/compat/engine.json) includes request and response schemas.", ""]
    for status in ("unsupported", "partial", "unclassified"):
        entries = [(name, op) for name, op in ops.items() if op["status"] == status]
        table = ["| Request | Operation |", "| --- | --- |"]
        for name, op in entries:
            link = f'[{name}](../{op["source"]})' if "source" in op else name
            table.append(f'| `{op["method"]} {op["path"]}` | {link} |')
        lines += fold(f"{status.capitalize()} operations ({len(entries)})", table)
    create = ops["ContainerCreate"]["request_fields"]
    lines += fold("Container creation limits", [
        "These classifications apply to non-default values on `POST /containers/create` only.", "",
        *[f"- **{section}** — {names(group(fields, 'unsupported'))} unsupported."
          for section, fields in create.items()], "",
        "See the [image process policy](DETACHED.md#image-process-policy) for capability and identity limits.",
    ])
    lines += ["## What we tested", "",
              f'The [comparison suite](../src/wick/compose/compare.py) matched {len(projects)} projects across',
              f'{sum(len(v["modes"]) for v in projects.values())} configuration comparisons. Both tools rejected',
              f'{len(tests["rejected"])} invalid inputs. Error wording can differ. These fixtures do not test VM startup.',
              "See [recorded cases and output fields](../src/wick/compat/compose/evidence.json).", "",
              "## Reproduce", "", "```sh",
              "zig build wick-compat           # print the summary",
              "zig build wick-compat-report    # write zig-out/compat/report.json and report.md",
              "zig build wick-compat-check     # offline drift checks",
              "zig build wick-compat-test      # compare with Docker Compose 5.8.1",
              "```", "", "See [maintenance instructions](CLI.md#compatibility-reports).",
              "", "<!-- Generated by src/wick/compat/report.py. -->", ""]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    options = parser.add_mutually_exclusive_group()
    options.add_argument("--write", action="store_true")
    options.add_argument("--check", action="store_true")
    options.add_argument("--output", type=Path, nargs="?", const=ROOT / "zig-out/compat")
    args = parser.parse_args()
    data = inventory()
    small, full = summary(data), details(data)
    if args.output:
        args.output.mkdir(parents=True, exist_ok=True)
        (args.output / "report.json").write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
        (args.output / "report.md").write_text(
            full.replace("](../src/", "](../../src/").replace("](CLI.md", "](../../agents/CLI.md")
            .replace("](DETACHED.md", "](../../agents/DETACHED.md"))
    elif args.check or args.write:
        for path, content in ((README, replace_summary(README.read_text(), small)), (DETAIL, full)):
            if args.write:
                path.write_text(content)
            elif not path.exists() or path.read_text() != content:
                raise SystemExit(f"Stale {path.name}. Run python3 -B src/wick/compat/report.py --write")
    else:
        print(small)


if __name__ == "__main__":
    main()
