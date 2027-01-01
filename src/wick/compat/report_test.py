"""Offline invariants for the inventory and its two presentations."""
import json
import unittest
from pathlib import Path
import tempfile
from unittest.mock import patch

from handlers import registrations
from generate import tree
from diff import changes
from discover import latest, propose
from engine_snapshot import project
from refresh import fetch, url
from pins import PINS, version

from catalog import classify, fields, inventory
from report import START, END, cli_scores, field_score, replace_summary, score, summary


class Reports(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = inventory()

    def test_command_registrations(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "exec.json"
            for row in ({"flags": ["tty", "tty"]}, {"flags": [], "allow_false": ["tty"]},
                        {"flags": ["tty"], "allow_fales": []}, {"flags": "tty"}):
                path.write_text(json.dumps(row))
                with self.assertRaises(ValueError):
                    registrations(root)
        with patch.dict("generate.DOCKER", {"exec": {"flags": ["user"], "allow_false": ["user"]}}):
            with self.assertRaisesRegex(ValueError, "must be boolean"):
                tree(False)

    def test_independent_command_policy(self):
        with patch.dict("generate.DOCKER", {"exec": {"flags": ["tty"], "allow_false": ["tty"]}}):
            _, rows = tree(False)
            for name in ("exec", "container exec"):
                self.assertEqual(rows[name]["handled"], {"tty"})
                self.assertEqual(rows[name]["allow_false"], {"tty"})
            self.assertNotEqual(rows["run"]["handled"], {"tty"})

    def test_scope_is_separate_from_runtime_support(self):
        docker = self.data["docker"]["commands"]
        self.assertEqual(docker["service create"]["scope"], "excluded")
        self.assertNotIn("scope", docker["push"])
        for name in ("run", "create", "container run", "container create"):
            row = docker[name]
            self.assertIn("gpus", row["excluded_flags"])
            self.assertNotIn("ipc", row["excluded_flags"])
            self.assertTrue(set(row["excluded_flags"]).issubset(row["unsupported"]))
        model = self.data["model"]
        self.assertEqual(model["service"]["credential_spec"], "excluded")
        self.assertEqual(model["service"]["ipc"], "partial")
        self.assertEqual(model["service"]["provider"], "partial")
        self.assertIn("does not execute", model["limitations"]["provider"])
        for field in ("service.provider.type", "service.provider.options"):
            self.assertEqual(model["nested"][field], "partial")
        for field in ("group_add", "ulimits", "umask", "init", "devices", "device_cgroup_rules", "userns_mode", "cgroup"):
            self.assertEqual(model["service"][field], "partial")
        host = self.data["engine"]["operations"]["ContainerCreate"]["request_fields"]["HostConfig"]
        for field in ("GroupAdd", "Ulimits", "Init", "Devices", "DeviceCgroupRules", "UsernsMode", "CgroupnsMode"):
            self.assertEqual(host[field], "partial")
        self.assertEqual(model["project"]["secrets"], "partial")
        ops = self.data["engine"]["operations"]
        self.assertEqual(ops["SecretList"]["status"], "excluded")
        self.assertEqual(ops["ContainerCreate"]["request_fields"]["HostConfig"]["Runtime"], "excluded")

    def test_model_runner_is_excluded(self):
        config = self.data["compose"]["commands"]["config"]
        self.assertIn("models", config["excluded_flags"])
        self.assertIn("models", config["unsupported"])
        model = self.data["model"]
        for scope in ("project", "service"):
            self.assertEqual(model[scope]["models"], "excluded")
        for field in ("model.name", "model.model", "model.context_size", "model.runtime_flags",
                      "container_spec.models.endpoint_var", "container_spec.models.model_var"):
            self.assertEqual(model["nested"][field], "excluded")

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
        self.assertEqual(score(253, 254), "99.6% (253/254)")
        self.assertEqual(score(254, 254), "100% (254/254)")
        self.assertNotIn("100", score(2999, 3000).split("%")[0])

    def test_scope_omits_only_explicit_exclusions(self):
        missing = dict(handler="unsupported", accepted=[], unsupported=["other"], delegated=[])
        rows = {
            "swarm": missing,
            "swarm init": dict(missing, scope="excluded", excluded_flags=["other"]),
            "run": dict(missing, handler="engine", accepted=["tty"], excluded_flags=["other"]),
            "push": missing,
            "build": dict(missing, handler="build", unsupported=[], delegated=["tag", "output"]),
        }
        self.assertEqual(cli_scores(rows, ["tag"]), ("50% (2/4)", "33% (2/6)"))
        self.assertEqual(cli_scores(rows, ["tag"], scoped=True), ("67% (2/3)", "50% (2/4)"))
        fields = dict(version="ignored", image="partial", deploy="excluded", other="unsupported")
        self.assertEqual(field_score(fields, scoped=True), "33% (1/3)")
        self.assertEqual(field_score(dict(deploy="excluded"), scoped=True), "—")

    def test_buildx(self):
        buildx = self.data["buildx"]
        self.assertIn("print", buildx["commands"]["bake"]["accepted"])
        self.assertIn("jobs", buildx["commands"]["bake"]["unsupported"])
        self.assertEqual(buildx["targets"]["inherits"], "partial")
        self.assertEqual(buildx["targets"]["attest"], "partial")

    def test_nested_keys(self):
        model = self.data["model"]
        nested = model["nested"]
        self.assertEqual(nested["deployment.resources.limits.memory"], "excluded")
        self.assertEqual(nested["deployment.resources.reservations.memory"], "excluded")
        self.assertEqual(nested["workload_spec.ports.protocol"], "partial")
        self.assertNotIn("service.deploy", nested)
        self.assertFalse(any("^x-" in key for key in nested))
        declared = sum(path.split("/")[-2] == "properties" for path in model["fields"])
        self.assertEqual(declared, sum(len(model[k]) for k in ("project", "service", "nested")))

    def test_inventory_diff(self):
        before = {"docker run": {"flags": {"a": {}, "b": {}}}}
        after = {"docker run": {"flags": {"b": {"type": "bool"}, "c": {}}}}
        self.assertEqual(list(changes("docker", before, after)), [
            "- flag docker run --a", "~ flag docker run --b", "+ flag docker run --c"])
        self.assertEqual(list(changes("schema", {}, {"properties": {"key": {}}})),
                         ["+ field /properties/key"])

    def test_discovery(self):
        with tempfile.TemporaryDirectory() as tmp, patch("discover.download"):
            path = Path(tmp) / "meta"
            path.write_text('[{"name":"v2.9.0"},{"name":"v2.10.0"},{"name":"v3.0.0-rc1"}]')
            self.assertEqual(latest("docker", path), "2.10.0")
            path.write_text("/reference/api/engine/version/v1.9 /reference/api/engine/version/v1.57")
            self.assertEqual(latest("engine", path), "1.57")
            path.write_text('{"tag_name":"../../unsafe"}')
            with self.assertRaises(ValueError):
                latest("compose", path)

    def test_bad_download(self):
        with tempfile.TemporaryDirectory() as tmp, patch("refresh.download", return_value="bad"):
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                fetch("docker", Path(tmp))

    def test_buildx_reference_pin(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            with patch("refresh.download", return_value=PINS["buildx"]["darwin_arm64"]) as download:
                self.assertEqual(fetch("buildx-reference", directory), directory / "buildx-reference")
                download.assert_called_once_with(url("buildx-reference", version("buildx")),
                                                 directory / "buildx-reference")
            with patch("discover.latest", return_value="999.0.0"), \
                    patch("discover.download", side_effect=["source", "binary"]) as download:
                self.assertEqual(propose("buildx", directory),
                                 dict(version="999.0.0", sha256="source", darwin_arm64="binary"))
                download.assert_called_with(url("buildx-reference", "999.0.0"),
                                            directory / "buildx-reference")

    def test_engine_openapi(self):
        body = {"content": {"application/json": {"schema": {"type": "string"}}}}
        spec = {"openapi": "3.2.0", "info": {"version": "1.57"}, "servers": [{"url": "/v1.57"}],
                "components": {"schemas": {}}, "paths": {"/x": {"post": {
                    "operationId": "X", "requestBody": body, "responses": {"200": body}}}}}
        op = project(spec, "1.57")["operations"]["X"]
        self.assertEqual(op["requestBody"], body)
        self.assertEqual(op["responses"]["200"], body)
        with self.assertRaises(ValueError):
            project(spec, "1.52")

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
