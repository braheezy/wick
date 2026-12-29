"""Refresh the two Markdown summaries from the same samples as Pages."""
from build import ROOT, WORKLOADS, measurements, provenance


def replace(path, content):
    start, end = "<!-- wick-bench:start -->", "<!-- wick-bench:end -->"
    source = path.read_text()
    if source.count(start) != 1 or source.count(end) != 1:
        raise ValueError(f"Missing or duplicate benchmark markers in {path}")
    before, rest = source.split(start)
    _, after = rest.split(end)
    path.write_text(before + start + "\n" + content + "\n" + end + after)


def render(data, short):
    meta = provenance()
    lines = [
        "{bench_host}, 2 vCPUs and 8 GiB per VM, {bench_date}.".format(**meta),
        "Wick `{bench_wick}` ReleaseSafe, Kiri {bench_kiri} ({bench_kiri_backend}), "
        "Colima {bench_colima}, Docker CLI {bench_docker}.".format(**meta),
        "",
        "Median latency on a warm VM, lower is better." if short else
        "Median / slow tail (p95 latency, p05 throughput).",
        "",
        "| Workload | Wick | Kiri | Colima |",
        "| --- | ---: | ---: | ---: |",
    ]
    for key, label in WORKLOADS.items():
        unit, *columns = data[key]
        if short and key not in ("cli.run", "cli.exec", "api.lifecycle", "api.exec"):
            continue
        cells = []
        for median, tail in columns:
            if isinstance(median, str):
                cells.append(median)
            elif short:
                cells.append(f"{median:.2f} ms")
            else:
                cells.append(f"{median:.3f} / {tail:.3f}")
        name = label if short else f"{label} ({unit})"
        lines.append("| " + " | ".join([name, *cells]) + " |")
    return "\n".join(lines)


if __name__ == "__main__":
    data = measurements()
    replace(ROOT / "README.md", render(data, True))
    replace(ROOT / "agents/BENCHMARKS.md", render(data, False))
