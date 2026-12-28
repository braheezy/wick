"""Offline invariants for the inventory and its two presentations."""
import json
import unittest

from catalog import classify, fields, inventory
from report import START, END, cli_scores, field_score, replace_summary, summary


class Reports(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = inventory()

    def test_readme_boundary(self):
        text = "before\n" + START + "\nold\n" + END + "\nafter"
        small = summary(self.data)
        changed = replace_summary(text, small)
        self.assertEqual(changed, text.replace("old", small))
        self.assertEqual(changed, replace_summary(changed, small))
        for bad in ("", text + text, END + START):
            with self.assertRaises(ValueError):
                replace_summary(bad, small)

    def test_summary_percentages(self):
        build = dict(handler="build", accepted=[], unsupported=[], delegated=["tag", "other"])
        missing = dict(handler="unsupported", accepted=[], unsupported=["tag"], delegated=[])
        rows = {"global": missing, "image": missing, "image build": build, "push": missing}
        self.assertEqual(cli_scores(rows, ["tag"]), ("50% (1/2)", "33% (1/3)"))
        self.assertEqual(field_score({"name": "partial"}, {"name": "ignored"}), "50% (1/2)")
        self.assertEqual(field_score({}), "—")

    def test_buildx(self):
        buildx = self.data["buildx"]
        self.assertIn("print", buildx["commands"]["bake"]["accepted"])
        self.assertIn("jobs", buildx["commands"]["bake"]["unsupported"])
        self.assertEqual(buildx["targets"]["inherits"], "partial")
        self.assertEqual(buildx["targets"]["attest"], "unsupported")

    def test_classifications(self):
        for policy in ({}, {"partial": "a b"}, {"partial": "a", "ignored": "a"}):
            with self.assertRaises(ValueError):
                classify({"a"}, policy)

    def test_schema_paths(self):
        node = {"oneOf": [{"properties": {"a/b~": {"type": "string"}}},
                          {"properties": {"x": {"$ref": "#/definitions/X"}}}]}
        rows = dict(fields(node))
        self.assertEqual(rows["/oneOf/0/properties/a~1b~0"]["type"], "string")
        self.assertEqual(rows["/oneOf/1/properties/x"]["status"], "unclassified")

    def test_inventory(self):
        commands = self.data["compose"]["commands"]
        self.assertIn("detach", commands["up"]["accepted"])
        self.assertNotIn("log-filter", commands["up"]["accepted"])
        self.assertEqual(self.data["docker"]["commands"]["image build"]["handler"], "build")
        for surface in ("docker", "compose", "buildx"):
            for item in self.data[surface]["commands"].values():
                self.assertFalse(set(item["accepted"]) & set(item["unsupported"]))
        api = self.data["engine"]
        self.assertEqual(api["operations"]["ContainerCreate"]["request_fields"]
                         ["HostConfig"]["Privileged"], "unsupported")
        self.assertEqual(api["operations"]["ContainerCreate"]["status"], "partial")
        for section in ("engine", "model"):
            self.assertTrue(self.data[section]["fields"])
        self.assertEqual(self.data, json.loads(json.dumps(self.data)))


if __name__ == "__main__":
    unittest.main()
