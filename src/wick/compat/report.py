"""Render the small README block, a browsable report and the complete JSON inventory."""
import argparse
import json
from pathlib import Path

from pins import version
from catalog import ROOT, inventory

START = "<!-- wick-compat:start -->"
END = "<!-- wick-compat:end -->"
README = ROOT / "README.md"
DETAIL = ROOT / "agents/COMPAT.md"


def flags(row):
    accepted = len(row["accepted"])
    return f'{accepted} of {accepted + len(row["unsupported"])}'


def score(count, total):
    if not total:
        return "—"
    percent = f"{count / total:.0%}"
    if count < total and percent == "100%":
        percent = f"{count / total:.1%}"
        if percent == "100.0%":
            percent = ">99.9%"
    return f"{percent} ({count}/{total})"


def cli_scores(rows, build_flags=(), *, scoped=False):
    parents = {path.rpartition(" ")[0] for path in rows}
    leaves = [row for path, row in rows.items() if path != "global" and path not in parents]
    if scoped:
        leaves = [row for row in leaves if row.get("scope") != "excluded"]
    handled = sum(row["handler"] != "unsupported" for row in leaves)
    accepted = total = 0
    for row in leaves:
        accepted += len(row["accepted"]) + len(set(row["delegated"]).intersection(build_flags))
        total += len(row["accepted"]) + len(row["unsupported"]) + len(row["delegated"])
        if scoped:
            total -= len(row.get("excluded_flags", ()))
    return score(handled, len(leaves)), score(accepted, total)


def field_score(*scopes, scoped=False):
    statuses = [status for scope in scopes for status in scope.values()]
    if scoped:
        statuses = [status for status in statuses if status != "excluded"]
    return score(sum(status in ("partial", "supported") for status in statuses), len(statuses))


def summary(data):
    lines = [
        "## Compatibility", "",
        "| Coverage | In scope | Full upstream |",
        "| --- | ---: | ---: |",
    ]
    for key, label in (("docker", "Docker"), ("compose", "Compose"), ("buildx", "Buildx (including Bake)")):
        rows = data[key]["commands"]
        delegated = data["buildx"]["commands"]["build"]["accepted"] if key == "docker" else ()
        full = cli_scores(rows, delegated)
        scoped = cli_scores(rows, delegated, scoped=True)
        for metric, local, upstream in zip(("commands", "flags"), scoped, full):
            lines.append(f"| {label} {metric} | {local} | {upstream} |")

    model = data["model"]
    for label, fields in (
        ("Compose YAML keys", (model["project"], model["service"], model["nested"])),
        ("Bake HCL/JSON target attributes", (data["buildx"]["targets"],)),
    ):
        lines.append(f"| {label} | {field_score(*fields, scoped=True)} | {field_score(*fields)} |")

    lines.extend([
        "",
        "The **In scope** column excludes the features listed below. **Full upstream** keeps",
        "them in the totals. Both use pinned versions, count partial support and count flags",
        "separately for each command.",
        "Compose ignores the obsolete `version` key, so it receives no credit in either column.",
        "[See supported workflows and limits](agents/COMPAT.md).", "",
        "### Out of scope", "",
        "Wick runs local Linux containers in a managed VM on Apple Silicon Macs.", "",
        "- Docker Swarm commands (`config`, `node`, `secret`, `service`, `stack`, `swarm`) and Compose `deploy`. Local Compose configs and secrets are supported.",
        "- Docker Model Runner, including Compose `models` and `config --models`.",
        "- Windows CPU and I/O controls and credential specifications.",
        "- Custom container runtimes, GPU passthrough and physical disk I/O controls, including Compose `blkio_config`.",
    ])
    return "\n".join(lines)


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
    missing, delegated, excluded = [], [], []
    for path, item in rows.items():
        if item["handler"] == "unsupported" and path != "global":
            (excluded if item.get("scope") == "excluded" else missing).append(path)
        elif item["delegated"] or (label == "Docker" and item["handler"] == "build"):
            delegated.append(path)
        else:
            title = "Global flags" if path == "global" else path
            if not item["accepted"] and not item["unsupported"]:
                table += [f"- {title} — no local flags"]
                continue
            omitted = item.get("excluded_flags", [])
            table += fold(f'{title} — {flags(item)} flags accepted', [
                "**Accepted**", "", names(item["accepted"], "--"), "",
                *([f"- `--{key}`: {value}" for key, value in item["flag_limits"].items()]
                  + [""] if item.get("flag_limits") else []),
                "**Unsupported**", "", names(set(item["unsupported"]) - set(omitted), "--"),
                *(["", "**Outside Wick’s scope**", "", names(omitted, "--")] if omitted else [])])
    if excluded:
        table += ["", "**Outside Wick’s scope (Swarm)**", "", names(excluded)]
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
        "README percentages count leaf commands with handlers and accepted flags per leaf,",
        "including inherited flags even on unsupported commands. Global rows and command",
        "groups are excluded. Docker build flags count when accepted by the Buildx build parser.",
        "Compose YAML counts each named property at its schema definition, including nested keys.",
        "Bake counts target attributes only. Ignored keys receive no credit.", "",
        "Docker start --checkpoint and --checkpoint-dir are CLI forwarding only.",
        "The managed engine rejects restoration.",
        "See [checkpoint start](CLI.md#docker-checkpoint-start).", "",
        "## Deliberately unsupported features", "",
        "Wick targets local Linux containers in a managed VM on Apple Silicon Macs.",
        "Entries marked **excluded** count only in the full upstream totals and receive no credit.",
        "Skip them when choosing compatibility work. Other gaps have no implied delivery date.", "",
        "- Swarm cluster management is outside the local runtime. Local Compose secrets and configs are separate.",
        "- Native Compose rejects `deploy`. Set `scale`, `mem_limit`, `cpus` and `pids_limit` directly on services.",
        "- Docker Model Runner is outside Wick’s scope, including `docker model`,",
        "  `compose config --models` and Compose project and service `models` declarations.",
        "- Windows CPU and I/O controls and Windows credential specs do not apply to Linux containers.",
        "- Wick manages the container runtime and offers no GPU passthrough or physical disk controls.",
        "  Compose blkio_config is excluded as a whole for now. Guest resource limits remain relevant.", "",
        "Mac bind mounts do not promise Linux mount propagation or SELinux relabeling.",
        "These are limits on specific options within otherwise supported mounts.", "",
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
        "**Project fields outside Wick’s scope**", "", names(group(model["project"], "excluded")), "",
        "**Service fields outside Wick’s scope**", "", names(group(model["service"], "excluded")), "",
        "**Unsupported service fields**", "", names(group(model["service"], "unsupported")), "",
        "**Partially supported service fields**", "", names(group(model["service"], "partial")),
    ])
    lines += fold("Nested Compose keys (schema paths)", [
        "**Partial support**", "", names(group(model["nested"], "partial")), "",
        "**Outside Wick’s scope**", "", names(group(model["nested"], "excluded")), "",
        "**Unclassified**", "", names(group(model["nested"], "unclassified")),
    ])
    lines += ["## Command reference", "", "Counts include inherited options in each command scope.",
              "Aliases and Wick extensions are excluded. A group can have working subcommands",
              "even when the group itself has no direct handler.", ""]
    lines += fold("Missing compose up flags", [names(data["compose"]["commands"]["up"]["unsupported"], "--")])
    lines += commands(data["compose"], "Compose") + commands(data["docker"], "Docker")
    lines += commands(data["buildx"], "Buildx")
    lines += fold("Bake target attributes (HCL and JSON)", [
        "**Partially supported**", "", names(group(data["buildx"]["targets"], "partial")), "",
        "**Unsupported**", "", names(group(data["buildx"]["targets"], "unsupported")),
    ])
    lines += ["## Engine API " + version("engine"), "",
              "Partial means a handler exists. Unclassified means we haven’t assessed the operation.",
              "The [upstream inventory](../src/wick/compat/engine.json) includes request and response schemas.", ""]
    for status in ("excluded", "unsupported", "partial", "unclassified"):
        entries = [(name, op) for name, op in ops.items() if op["status"] == status]
        table = ["| Request | Operation |", "| --- | --- |"]
        for name, op in entries:
            link = f'[{name}](../{op["source"]})' if "source" in op else name
            table.append(f'| `{op["method"]} {op["path"]}` | {link} |')
        lines += fold(f"{status.capitalize()} operations ({len(entries)})", table)
    create = ops["ContainerCreate"]["request_fields"]
    lines += fold("Container creation limits", [
        "These classifications apply to non-default values on `POST /containers/create` only.", "",
        *[f"- **{section}** — {names(group(fields, 'excluded'))} outside Wick’s scope."
          for section, fields in create.items() if "excluded" in fields.values()],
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
              "zig build wick-compat-test      # compare with Docker Compose " + version("compose"),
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
