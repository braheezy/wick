"""Offline checks against the published files, including project-relative links."""
import csv
from html.parser import HTMLParser
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import build
import dev
from urllib.parse import urlsplit

from build import OUT, PAGES, WORKLOADS, inventory, measurements


class Document(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.links = []
        self.anchors = set()
        self.current = []
        self.reference_current = []
        self.terms = []
        self.stat = {}
        self.mode = None
        self.feed(path.read_text())
        self.close()

    def handle_starttag(self, tag, attrs):
        attr = dict(attrs)
        if "id" in attr:
            self.anchors.add(attr["id"])
        if attr.get("aria-current") == "page":
            self.current.append(attr["href"])
        if attr.get("aria-current") == "location":
            self.reference_current.append(attr["href"])
        for key in ("href", "src"):
            if key in attr:
                self.links.append(urlsplit(attr[key]))
        if tag == "table":
            self.mode = attr.get("data-stat")
        if tag == "tbody" and self.mode:
            self.stat.setdefault(self.mode, 0)
        if tag == "td" and self.mode and "aria-hidden" in attr:
            self.stat[self.mode] += 1
        if attr.get("class") == "entry":
            self.terms.append(tag)


class ComposeFlags(HTMLParser):
    """Read command names and flag statuses as printed in the guide."""
    def __init__(self):
        super().__init__()
        self.flags = {}
        self.text = []
        self.depth = 0
        self.feed((OUT / "compose.html").read_text())
        self.close()

    def handle_starttag(self, tag, attrs):
        if tag == "div":
            if self.depth or dict(attrs).get("id") == "compose-flags":
                self.depth += 1
        if self.depth and tag in ("summary", "dt", "dd"):
            self.text.clear()

    def handle_data(self, data):
        if self.depth:
            self.text.append(data)

    def handle_endtag(self, tag):
        if not self.depth:
            return
        if tag == "div":
            self.depth -= 1
        if tag == "summary":
            self.command = "".join(self.text)
            self.flags[self.command] = {}
        elif tag == "dt":
            self.flag = "".join(self.text)
        elif tag == "dd":
            self.flags[self.command][self.flag] = "".join(self.text)


class LocalEditor(unittest.TestCase):
    def test_save_and_remove(self):
        source = '<p>One</p><p>Two <a href="$repo">link</a> $projects <code>wick</code></p>'
        with TemporaryDirectory() as directory, patch.object(build, "SITE", Path(directory)):
            path = build.SITE / "index.html"
            path.write_text(source)
            edit = dict(page="index", revision=dev.revision(source), index=0, action="remove")
            version = dev.save(edit)
            self.assertIsNone(dev.save(edit))
            dev.save(dict(edit, revision=version, action="edit", text="A & $B <C>"))
            self.assertEqual(path.read_text(),
                             '<p>A &amp; &#36;B &lt;C&gt; <a href="$repo">link</a> $projects <code>wick</code></p>')
            self.assertEqual(len(dev.Copy(path.read_text()).fields), 3)
            dev.save(dict(edit, revision=dev.revision(path.read_text()),
                          action="edit", index=2, text=""))
            self.assertNotIn(">wick<", path.read_text())
            self.assertEqual(len(dev.Copy(path.read_text()).fields), 2)
            with self.assertRaises(ValueError):
                dev.save(dict(edit, page="../index"))

    def test_static_output(self):
        for page in build.page_names(build.reference_values(inventory())):
            html = (OUT / (page + ".html")).read_text()
            self.assertNotIn("data-copy", html)
            self.assertNotIn("/_copy.js", html)


class PublishedSite(unittest.TestCase):
    def test_navigation(self):
        topics = build.manual.pages(inventory())
        pages = {key + ".html": Document(OUT / (key + ".html")) for key in (*PAGES, *topics)}
        top = {key + ".html" for key in PAGES}
        for name, page in pages.items():
            topic = topics.get(name[:-5])
            self.assertEqual(page.current, [topic.parent + ".html" if topic else name])
            self.assertEqual(page.reference_current, [name] if topic else [])
            self.assertTrue(top <= {link.path for link in page.links})
            for link in page.links:
                if link.scheme == "https":
                    continue
                path = link.path or name
                self.assertFalse(link.netloc or path.startswith("/"))
                self.assertTrue((OUT / path).is_file(), path)
                if link.fragment:
                    self.assertIn(link.fragment, pages[path].anchors)

    def test_benchmarks(self):
        with (OUT / "benchmarks.csv").open() as file:
            rows = list(csv.DictReader(file))
        self.assertEqual([row["workload"] for row in rows], list(WORKLOADS))
        data = measurements()
        for row in rows:
            unit, wick, kiri, colima = data[row["workload"]]
            self.assertEqual(list(row.values())[1:], [unit, *map(str, wick + kiri + colima)])
        page = OUT / "benchmarks.html"
        self.assertEqual(Document(page).stat, {"median": len(rows), "tail": len(rows)})
        self.assertEqual(list(rows[0])[-2:], ["colima_median", "colima_tail"])
        html = page.read_text()
        run = json.loads(build.BENCHMARKS.read_text())
        self.assertIn(f'/commit/{run["wick"]}', html)
        self.assertIn(f'Kiri {run["kiri"]} ({run["kiri_backend"]})', html)
        self.assertEqual("over vsock" in html, run["kiri_vsock_fallback"])
        self.assertIn("<th>Wick</th><th>Kiri</th><th>Colima</th>", html)
        self.assertEqual(html.count('<i style="width:'), 2 * 3 * len(rows))

    def test_benchmark_tables_match_samples(self):
        from benchmark_docs import render
        data = measurements()
        for path, short in [("README.md", True), ("agents/BENCHMARKS.md", False)]:
            self.assertIn(render(data, short), (build.ROOT / path).read_text())

    def test_inventory(self):
        data = json.loads((OUT / "compatibility.json").read_text())
        self.assertEqual(data, inventory())
        total = sum(len(data[key]["commands"]) for key in ("docker", "compose", "buildx"))
        total += len(data["buildx"]["targets"])
        total += sum(len(data["model"][key]) for key in ("project", "service"))
        total += len(data["engine"]["operations"])
        self.assertEqual(len(Document(OUT / "compatibility.html").terms), total)

    def test_compose_flags(self):
        expected = {}
        for key, command in inventory()["compose"]["commands"].items():
            if command["handler"] == "unsupported" and key != "global":
                continue
            flags = {"--" + name: status.capitalize()
                     for status in ("accepted", "unsupported") for name in command[status]}
            if flags:
                name = "(global flags)" if key == "global" else key
                expected["compose " + name] = flags
        # Extensions must be searchable without affecting the upstream totals.
        _, _, extra = build.manual.prepare(inventory())
        for key, flags in extra.items():
            expected.setdefault("compose " + key, {}).update(
                {"--" + flag: "Wick option" for flag in flags})
        self.assertEqual(ComposeFlags().flags, expected)
        self.assertIn("--log-filter", expected["compose up"])
        self.assertIn("--page", expected["compose cat"])


if __name__ == "__main__":
    unittest.main()
