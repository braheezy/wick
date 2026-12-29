"""Build standalone Pages files from the same inventories and measurements as the repo."""
import csv
from html import escape
import json
import math
import statistics
from datetime import date
import re
from pathlib import Path
from string import Template
import sys

SITE = Path(__file__).resolve().parent
ROOT = SITE.parent
sys.path.insert(0, str(ROOT / "src/wick/compat"))
from catalog import inventory
import manual

OUT = ROOT / "zig-out/pages"
REPO = "https://github.com/braheezy/wick"
PAGES = {
    "index": ("Install", "Install Wick with Homebrew on an Apple silicon Mac and start a Compose project."),
    "compose": ("Compose", "Explore Wick’s Compose extensions and look up supported flags."),
    "cli": ("CLI reference", "Manage Wick’s VM, preview a project and filter service logs."),
    "benchmarks": ("Benchmarks", "Compare Wick, Kiri and Colima on container startup, storage and networking."),
    "compatibility": ("Compatibility", "Look up Docker commands, Compose fields and Engine API support in Wick."),
    "architecture": ("Wisp", "How Wick runs Linux containers using Wisp on macOS."),
}
WORKLOADS = {
    "cli.run": "Run a container", "cli.exec": "Exec in a container",
    "api.lifecycle": "API lifecycle", "api.exec": "API exec",
    "cli.pull.warm": "Pull a cached image", "cli.build": "Build an image",
    "storage.bind.read": "Read a bind mount", "storage.bind.write": "Write a bind mount",
    "storage.volume.read": "Read a volume", "storage.volume.write": "Write a volume",
    "cli.stdout": "Standard output", "cli.stdin": "Standard input",
    "resources.density": "Batch lifecycle", "cli.parallel": "Parallel runs",
    "network.iperf.single": "One stream", "network.iperf.parallel": "Four streams",
    "network.http.connections": "HTTP connections",
}


ENGINES = ("wick", "kiri", "colima")
BENCHMARKS = ROOT / "agents/benchmarks.json"


def provenance():
    run = json.loads(BENCHMARKS.read_text())
    network_note = ""
    if run["kiri_vsock_fallback"]:
        network_note = "<p>Kiri forwarded published ports over vsock after reporting that NAT was unreachable.</p>"
    return {f"bench_{key}": escape(str(run[key])) for key in ("host", "docker", "kiri_backend", *ENGINES)} | {
        "bench_network_note": network_note,
        "bench_date": date.fromisoformat(run["date"]).strftime("%B %d, %Y")}


def measurements():
    rows = json.loads(BENCHMARKS.read_text())["workloads"]
    if rows.keys() != WORKLOADS.keys():
        raise ValueError(rows.keys() ^ WORKLOADS.keys())
    data = {}
    for key, row in rows.items():
        unit = row["unit"]
        count = 30 if key in ("cli.run", "cli.exec", "api.lifecycle", "api.exec") else 5
        results = []
        for engine in ENGINES:
            values = row[engine]
            if values in ("failed", "blocked", "unsupported"):
                results.append([values, values])
                continue
            if len(values) != count or not all(math.isfinite(n) and n > 0 for n in values):
                raise ValueError((key, engine))
            tail = sorted(values, reverse=unit != "ms")[math.ceil(count * .95) - 1]
            results.append([round(float(n), 3) for n in (statistics.median(values), tail)])
        data[key] = (unit, *results)
    return data


def charts():
    data = measurements()
    with (OUT / "benchmarks.csv").open("w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(["workload", "unit", *(f"{e}_{stat}" for e in ENGINES for stat in ("median", "tail"))])
        for key in WORKLOADS:
            unit, *results = data[key]
            writer.writerow([key, unit, *sum(results, [])])
    html = []
    titles = {"ms": "Latency", "MiB/s": "Storage and streams", "containers/s": "Container throughput",
              "Gbit/s": "Network throughput", "requests/s": "HTTP throughput"}
    for unit in dict.fromkeys(data[key][0] for key in WORKLOADS):
        direction = "lower" if unit == "ms" else "higher"
        html.append(f'<h2>{titles[unit]} <small>{unit}, {direction} is better</small></h2>')
        for idx, stat in enumerate(("median", "tail")):
            description = "Slow tail" if idx else "Median"
            html.append(f'<table data-stat="{stat}"><caption>{description} ({unit})</caption>'
                        '<thead><tr><th>Workload</th>'
                        '<th aria-label="Relative values"></th><th>Wick</th><th>Kiri</th><th>Colima</th></tr></thead><tbody>')
            for key, label in WORKLOADS.items():
                measure, *results = data[key]
                if measure != unit:
                    continue
                values = [pair[idx] for pair in results]
                measured = [n for n in values if isinstance(n, float)]
                maximum = max(measured, default=1)
                best = (min if unit == "ms" else max)(measured, default=None)
                bars = "".join(f'<i style="width:{100*n/maximum:.2f}%"></i>'
                               if isinstance(n, float) else '<i style="width:0"></i>' for n in values)
                cells = []
                for n in values:
                    if isinstance(n, str):
                        cells.append(f'<td class="missing">{n}</td>')
                    else:
                        mark = ' class="winner"' if n == best else ""
                        annotation = '<span class="sr">Best result: </span>' if n == best else ""
                        cells.append(f'<td{mark}>{annotation}{n:,.{1 if n >= 100 else 3}f}</td>')
                cells = "".join(cells)
                html.append(f'<tr><th scope="row">{label}</th><td aria-hidden="true">{bars}</td>{cells}</tr>')
            html.append("</tbody></table>")
    return "\n".join(html)


def code(text):
    return f"<code>{escape(text)}</code>"


def listing(label, entries):
    body = "".join(f'<div class="entry"><dt>{code(key)}</dt><dd>{value}</dd></div>' for key, value in entries)
    return f'<details><summary>{label}</summary><dl>{body}</dl></details>'


def compose_flags(rows, extra):
    """Search the reference commands without changing upstream coverage counts."""
    for key in sorted(rows.keys() | extra.keys(), key=lambda name: (name != "up", name)):
        row = rows.get(key)
        if row and row["handler"] == "unsupported" and key != "global":
            continue
        flags = {f: status.capitalize() for status in ("accepted", "unsupported")
                 for f in (row[status] if row else ())}
        count = (f'{len(row["accepted"])} of {len(flags)} Docker flags accepted by the parser'
                 if row else "Wick-specific command")
        # A flag accepted by Wick in a scope where upstream lacks it.
        flags.update({flag: "Wick option" for flag in extra.get(key, ())})
        if not flags:
            continue
        name = "compose " + ("(global flags)" if key == "global" else key)
        first = ("wait", "wait-timeout", "exit-code-from") if key == "up" else ()
        items = sorted(flags, key=lambda f: (first.index(f) if f in first else len(first), f))
        lines = "".join(f'<div><dt>{code("--" + f)}</dt><dd>{flags[f]}</dd></div>'
                        for f in items)
        opened = " open" if key == "up" else ""
        slug = "cli-compose" + ("-" + key if key != "global" else "")
        yield (f'<details{opened}><summary>{code(name)}</summary><p>{count}</p>'
               f'<dl>{lines}</dl><a class="command-page" href="{slug}.html">Command reference</a></details>')


def commands(info, prefix):
    rows = info["commands"]
    for key in sorted(rows, key=lambda key: (rows[key]["handler"] == "unsupported", key)):
        row = rows[key]
        name = prefix + (" (global flags)" if key == "global" else " " + key)
        if row["handler"] == "unsupported" and key != "global":
            yield name, "No direct handler"
        elif prefix == "wick" and row["handler"] == "build":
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
    parts = []
    for key, title, prefix in (("compose", "Compose", "wick compose"), ("docker", "Docker", "wick"),
                               ("buildx", "Buildx", "wick buildx")):
        info = data[key]
        parts.append(listing(f'{title} {info["version"]} commands', commands(info, prefix)))
    for key in ("project", "service"):
        rows = [(name, status.capitalize() + " " + escape(model["limitations"].get(name, "")))
                for name, status in sorted(model[key].items())]
        parts.append(listing(f"Compose {key} fields", rows))
    parts.append(listing("Bake target attributes", [
        (key, status.capitalize()) for key, status in sorted(data["buildx"]["targets"].items())]))
    parts.append(listing("Engine API 1.52", [
        (op["method"] + " " + op["path"], op["status"].capitalize() + " " + code(name))
        for name, op in sorted(api.items(), key=lambda item: item[1]["path"])]))
    return "\n".join(parts)


def source_path(slug):
    """Only authored pages in the site and reference directories are writable."""
    if not isinstance(slug, str):
        return None
    if slug in PAGES:
        return SITE / f"{slug}.html"
    if re.fullmatch(r"[a-z0-9-]+", slug):
        path = SITE / "reference" / f"{slug}.html"
        if path.is_file():
            return path
    return None


def page_names(values):
    return (*PAGES, *values["_topics"])


def field_values(model):
    result = {}
    for scope, slug in (("project", "compose-file"), ("service", "compose-services")):
        path = source_path(slug)
        anchors = set(re.findall(r'<h2 id="([^"]+)"', path.read_text()))
        result[f"{scope}_fields"] = manual.field_table(model, scope, anchors)
    return result


def reference_values(data):
    tests = data["config_comparison"]
    topics, options, extra = manual.prepare(data)
    return dict(repo=REPO, projects=len(tests["projects"]), invalid=len(tests["rejected"]),
                compose=tests["reference"], groups=reference(data),
                compose_flags="\n".join(compose_flags(data["compose"]["commands"], extra)),
                _topics=topics, _options=options, **field_values(data["model"]))


def build():
    OUT.mkdir(parents=True, exist_ok=True)
    data = inventory()
    (OUT / "compatibility.json").write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
    for asset in ("wick.css", "wick.js", "wordmark.svg", "candle.svg", "bricolage-grotesque.woff2", "bricolage-grotesque-license.txt"):
        (OUT / asset).write_bytes((SITE / asset).read_bytes())
    values = reference_values(data)
    values.update(provenance(), tables=charts())
    for page in page_names(values):
        path = source_path(page)
        source = path.read_text() if path else ""
        (OUT / f"{page}.html").write_text(render(page, source, values))
    return values


def render(page, source, values):
    topic = manual.ROOT_TOPIC if page == "cli" else values["_topics"].get(page)
    parent = topic.parent if topic else page
    label, description = PAGES[page] if page in PAGES else (topic.title, topic.description)
    layout = Template((SITE / "layout.html").read_text())
    nav = []
    for path, (text, _) in PAGES.items():
        current = ' aria-current="page"' if path == parent else ""
        nav.append(f'<a href="{path}.html"{current}>{text}</a>')
        if path == parent and parent in ("cli", "compose"):
            nav.append(manual.navigation(page, values["_topics"], parent))
    content = Template(source).substitute(values)
    if topic:
        content = manual.render(page, topic, content, values["_options"])
    return layout.substitute(title=f"{label} · Wick", description=description, repo=REPO,
                             navigation="\n".join(nav), content=content)


if __name__ == "__main__":
    build()
