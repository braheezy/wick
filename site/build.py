"""Build standalone Pages files from the same inventories and measurements as the repo."""
import csv
from html import escape
import json
import math
from pathlib import Path
from string import Template
import sys

SITE = Path(__file__).resolve().parent
ROOT = SITE.parent
sys.path.insert(0, str(ROOT / "src/wick/compat"))
from catalog import inventory

OUT = ROOT / "zig-out/pages"
REPO = "https://github.com/braheezy/wick"
PAGES = {
    "index": ("Install", "Install Wick with Homebrew on an Apple silicon Mac and start a Compose project."),
    "cli": ("Wick CLI", "Manage Wick’s VM, preview a project and filter service logs."),
    "benchmarks": ("Benchmarks", "Compare container startup, storage and network measurements on an M3 Pro."),
    "architecture": ("Architecture", "How Wick runs Linux containers using Wisp on macOS."),
    "compatibility": ("Compatibility", "Look up Docker commands, Compose fields and Engine API support in Wick."),
}
WORKLOADS = {
    "cli.run": "Run a container", "cli.exec": "Exec in a container",
    "api.lifecycle": "API lifecycle", "api.exec": "API exec",
    "cli.pull.warm": "Pull a cached image", "cli.build": "Build an image",
    "storage.bind.read": "Read a bind mount", "storage.bind.write": "Write a bind mount",
    "storage.volume.read": "Read a volume", "storage.volume.write": "Write a volume",
    "cli.stdout": "Standard output", "cli.stdin": "Standard input",
    "resources.density": "Batch startup", "cli.parallel": "Parallel runs",
    "network.iperf.single": "One stream", "network.iperf.parallel": "Four streams",
    "network.http.connections": "HTTP connections",
}


def pair(raw):
    if raw in ("unsupported", "failed"):
        return [raw, raw]
    values = [float(n) for n in raw.split(" / ")]
    if len(values) != 2 or not all(math.isfinite(n) and n > 0 for n in values):
        raise ValueError(raw)
    return values


def measurements():
    source = (ROOT / "agents/BENCHMARKS.md").read_text()
    section = source.split("### Full comparison after density and stream optimizations\n", 1)[1].split("\n### ", 1)[0]
    if "December 18, 2026. Wick `51061ee` ReleaseSafe ran first, then Kiri 0.3.3." not in section:
        raise ValueError("Update the benchmark provenance before changing runs")
    data = {}
    for line in section.splitlines():
        if not line.startswith("| ") or line.startswith(("| Workload ", "| ---")):
            continue
        key, unit, kiri, wick, _ = line.strip("|").split("|")
        key = key.strip()
        if key in data:
            raise ValueError(key)
        data[key] = (unit.strip(), pair(wick.strip()), pair(kiri.strip()))
    if data.keys() != WORKLOADS.keys():
        raise ValueError(data.keys() ^ WORKLOADS.keys())
    return data


def charts():
    data = measurements()
    with (OUT / "benchmarks.csv").open("w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(["workload", "unit", "wick_median", "wick_tail", "kiri_median", "kiri_tail"])
        for key, (unit, wick, kiri) in data.items():
            writer.writerow([key, unit, *wick, *kiri])
    html = []
    titles = {"ms": "Latency", "MiB/s": "Storage and streams", "containers/s": "Container throughput",
              "Gbit/s": "Network throughput", "requests/s": "HTTP throughput"}
    for unit in dict.fromkeys(data[key][0] for key in WORKLOADS):
        direction = "lower" if unit == "ms" else "higher"
        html.append(f'<h2>{titles[unit]} <small>{unit} · {direction} is better</small></h2>')
        for idx, stat in enumerate(("median", "tail")):
            hidden = " hidden" if idx else ""
            html.append(f'<table data-stat="{stat}"{hidden}><thead><tr><th>Workload</th>'
                        '<th aria-label="Relative values"></th><th>Wick</th><th>Kiri</th></tr></thead><tbody>')
            for key, label in WORKLOADS.items():
                measure, wick, kiri = data[key]
                if measure != unit:
                    continue
                values = wick[idx], kiri[idx]
                bars = ""
                if all(isinstance(n, float) for n in values):
                    bars = "".join(f'<i style="width:{100*n/max(values):.2f}%"></i>' for n in values)
                cells = "".join(f"<td>{n:,.3f}</td>" if isinstance(n, float) else f"<td>{n}</td>" for n in values)
                html.append(f'<tr><th scope="row">{label}</th><td aria-hidden="true">{bars}</td>{cells}</tr>')
            html.append("</tbody></table>")
    return "\n".join(html)


def code(text):
    return f"<code>{escape(text)}</code>"


def listing(label, entries):
    body = "".join(f'<div class="entry"><dt>{code(key)}</dt><dd>{value}</dd></div>' for key, value in entries)
    return f'<details><summary>{label}</summary><dl>{body}</dl></details>'


def commands(info, compose):
    rows = info["commands"]
    for key in sorted(rows, key=lambda key: (rows[key]["handler"] == "unsupported", key)):
        row = rows[key]
        name = "wick compose" if compose else "wick"
        name += " (global flags)" if key == "global" else " " + key
        if row["handler"] == "unsupported" and key != "global":
            yield name, "No direct handler"
        elif not compose and row["handler"] == "build":
            yield name, "Delegated to Buildx"
        else:
            flags = []
            for kind in ("accepted", "unsupported"):
                if row[kind]:
                    items = " ".join(code("--" + f) for f in row[kind])
                    flags.append(f"<p><b>{kind.capitalize()}</b> {items}</p>")
            yield name, "".join(flags) or "No flags in this scope"


def reference(data):
    model = data["model"]
    api = data["engine"]["operations"]
    parts = ['<p>Accepted flags work in at least one form. Values and combinations can have limits.</p>']
    for key, title in (("compose", "Compose"), ("docker", "Docker")):
        info = data[key]
        parts.append(listing(f'{title} {info["version"]} commands', commands(info, key == "compose")))
    parts.append('<p>Partial means Wick handles some forms. An unclassified operation hasn’t been assessed.</p>')
    for key in ("project", "service"):
        rows = [(name, status.capitalize() + " " + escape(model["limitations"].get(name, "")))
                for name, status in sorted(model[key].items())]
        parts.append(listing(f"Compose {key} fields", rows))
    parts.append(listing("Engine API 1.52", [
        (op["method"] + " " + op["path"], op["status"].capitalize() + " · " + escape(name))
        for name, op in sorted(api.items(), key=lambda item: item[1]["path"])]))
    return "\n".join(parts)


def build():
    OUT.mkdir(parents=True, exist_ok=True)
    data = inventory()
    (OUT / "compatibility.json").write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
    for asset in ("wick.css", "wick.js"):
        (OUT / asset).write_bytes((SITE / asset).read_bytes())
    layout = Template((SITE / "layout.html").read_text())
    tests = data["config_comparison"]
    values = dict(repo=REPO, projects=len(tests["projects"]), invalid=len(tests["rejected"]),
                  compose=tests["reference"], groups=reference(data), tables=charts())
    for page, (label, description) in PAGES.items():
        nav = []
        for path, (text, _) in PAGES.items():
            current = ' aria-current="page"' if path == page else ""
            if path == "cli":
                text = "CLI"
            nav.append(f'<a href="{path}.html"{current}>{text}</a>')
        content = Template((SITE / f"{page}.html").read_text()).substitute(values)
        html = layout.substitute(title=f"{label} · Wick", description=description, repo=REPO,
                                 navigation="\n".join(nav), content=content)
        (OUT / f"{page}.html").write_text(html)


if __name__ == "__main__":
    build()
