"""Offline checks against the published files, including project-relative links."""
import csv
from html.parser import HTMLParser
import json
import unittest
from urllib.parse import urlsplit

from build import OUT, PAGES, WORKLOADS, inventory, measurements


class Document(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.links = []
        self.anchors = set()
        self.current = []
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
        for key in ("href", "src"):
            if key in attr:
                self.links.append(urlsplit(attr[key]))
        if tag == "table":
            self.mode = attr["data-stat"]
        if tag == "tbody":
            self.stat.setdefault(self.mode, 0)
        if tag == "td" and "aria-hidden" in attr:
            self.stat[self.mode] += 1
        if attr.get("class") == "entry":
            self.terms.append(tag)


class PublishedSite(unittest.TestCase):
    def test_navigation(self):
        pages = {key + ".html": Document(OUT / (key + ".html")) for key in PAGES}
        for name, page in pages.items():
            self.assertEqual(page.current, [name])
            self.assertTrue(pages.keys() <= {link.path for link in page.links})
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
        self.assertEqual(len(measurements()), len(rows))
        self.assertEqual(Document(OUT / "benchmarks.html").stat,
                         {"median": len(rows), "tail": len(rows)})

    def test_inventory(self):
        data = json.loads((OUT / "compatibility.json").read_text())
        self.assertEqual(data, inventory())
        total = sum(len(data[key]["commands"]) for key in ("docker", "compose"))
        total += sum(len(data["model"][key]) for key in ("project", "service"))
        total += len(data["engine"]["operations"])
        self.assertEqual(len(Document(OUT / "compatibility.html").terms), total)


if __name__ == "__main__":
    unittest.main()
