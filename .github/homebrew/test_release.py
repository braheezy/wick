"""Exercise release gates without GitHub credentials or a Homebrew installation."""
import base64
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import release


class LocalReleaseTest(unittest.TestCase):
    tag = "v1.2.3"
    revision = "b" * 40

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dist = Path(tmp.name)
        self.stage(self.tag)

    def stage(self, tag):
        self.bottle = self.dist / f"wick-{tag[1:]}.arm64_tahoe.bottle.tar.gz"
        for asset in [self.bottle, *(self.dist / name for name in release.ASSETS)]:
            asset.write_bytes(b"fixture")
        self.info = release.manifest(self.dist, tag, self.revision)
        (self.dist / "manifest.json").write_text(json.dumps(self.info))

    @patch("release.check_remote")
    def test_stale_or_changed_release_never_reaches_github(self, remote):
        with self.assertRaises(ValueError):
            release.publish(self.dist, self.tag, "c" * 40)
        with self.assertRaises(ValueError):
            release.publish(self.dist, "v1.2.4", self.revision)
        self.bottle.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            release.publish(self.dist, self.tag, self.revision)
        self.bottle.unlink()
        with self.assertRaises(ValueError):
            release.publish(self.dist, self.tag, self.revision)
        remote.assert_not_called()

    @patch("release.check_remote", return_value="origin")
    @patch("release.remote_revision")
    @patch("release.run")
    def test_existing_tag_must_match(self, run, lookup, remote):
        lookup.return_value = "d" * 40
        with self.assertRaises(ValueError):
            release.publish(self.dist, self.tag, self.revision)
        run.assert_not_called()
        lookup.return_value = self.revision
        release.publish(self.dist, self.tag, self.revision)
        run.assert_called_once()
        args = run.call_args.args
        self.assertEqual(args[:4], ("gh", "release", "create", self.tag))
        self.assertIn("--verify-tag", args)
        self.assertNotIn("--prerelease", args)
        self.assertEqual(set(args[-3:]), {self.dist / name for name in self.info["assets"]})

    @patch("release.check_remote", return_value="origin")
    @patch("release.remote_revision")
    @patch("release.run")
    def test_new_prerelease_tag_and_recheck(self, run, lookup, remote):
        self.bottle.unlink()
        tag = "v1.2.3-rc.1"
        self.stage(tag)
        lookup.side_effect = [None, self.revision]
        release.publish(self.dist, tag, self.revision)
        clone, annotate, push, create = run.call_args_list
        self.assertIn(f"Wick local release {tag}", annotate.args)
        self.assertEqual(push.args, ("git", "push", "origin", f"refs/tags/{tag}:refs/tags/{tag}"))
        self.assertIn("--prerelease", create.args)

    @patch("release.api")
    @patch("release.read", return_value="git@github.com:braheezy/wick.git")
    def test_require_tag_protection_without_remote_main(self, read, api):
        api.return_value = []
        with self.assertRaises(ValueError):
            release.check_remote()
        api.side_effect = [[dict(target="tag", enforcement="active", id=42)], {
            "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
            "rules": [{"type": key} for key in ("creation", "update", "deletion")],
        }]
        self.assertEqual(release.check_remote(), read.return_value)
        self.assertEqual([c.args[0] for c in api.call_args_list], ["rulesets", "rulesets", "rulesets/42"])

    @patch("release.publish")
    @patch("release.prepare")
    def test_release_builds_once_and_reuses_existing_stage(self, prepare, publish):
        release.release(self.dist, self.tag, self.revision)
        prepare.assert_not_called()
        publish.assert_called_once_with(self.dist, self.tag, self.revision)
        publish.reset_mock()
        args = (self.dist / "new", self.tag, self.revision)
        prepare.side_effect = ValueError("failed test")
        with self.assertRaises(ValueError):
            release.release(*args)
        publish.assert_not_called()
        prepare.side_effect = None
        release.release(*args)
        publish.assert_called_once_with(*args)

    @patch("release.check_remote", return_value="origin")
    @patch("release.remote_revision")
    @patch("release.api")
    @patch("release.run")
    def test_tap_requires_stable_and_matching_assets(self, run, api, lookup, remote):
        with self.assertRaises(ValueError):
            release.tap(self.dist, self.tag + "-rc.1", self.revision)
        remote.assert_not_called()
        lookup.return_value = self.revision
        api.return_value = {"assets": []}
        with self.assertRaises(ValueError):
            release.tap(self.dist, self.tag, self.revision)
        run.assert_not_called()

    def test_tap_generates_only_a_guarded_formula_update(self):
        from test_formula import FormulaTest

        published = dict(tag_name=self.tag, draft=False, prerelease=False, assets=[
            {"name": name, "digest": "sha256:" + sha} for name, sha in self.info["assets"].items()
        ])
        original = base64.b64encode(FormulaTest.source.encode()).decode()
        current = json.dumps({"sha": "previous", "content": original})
        writes = []
        execute = release.run

        def local(*args, cwd=None):
            if args[0] == "gh":
                self.assertEqual(args[-4:], ("PUT", release.TAP, "--input", "update.json"))
                writes.append(json.loads((cwd / "update.json").read_text()))
            elif args[0] == "python3":
                execute(*args, cwd=cwd)
            else:
                self.assertEqual(args[:2], ("git", "diff"))

        with patch("release.check_remote"), patch("release.remote_revision", return_value=self.revision), \
                patch("release.read", return_value=current), patch("release.api", return_value=published), \
                patch("release.run", side_effect=local), patch("builtins.print"):
            release.tap(self.dist, self.tag, self.revision)
        update, = writes
        self.assertEqual((update["branch"], update["sha"]), ("main", "previous"))
        formula = base64.b64decode(update["content"]).decode()
        self.assertIn(self.info["assets"][self.bottle.name], formula)
        self.assertIn(self.revision, formula)

    @patch("release.read")
    def test_annotated_tag(self, read):
        ref = f"refs/tags/{self.tag}"
        read.return_value = f"{'c' * 40}\t{ref}\n{self.revision}\t{ref}^{{}}"
        self.assertEqual(release.remote_revision("origin", ref), self.revision)

    @patch("release.read", return_value="/opt/homebrew")
    @patch("release.run")
    def test_refuse_real_cellar_before_install(self, run, read):
        with self.assertRaisesRegex(ValueError, "temporary installation"):
            release.bottle(self.dist, self.dist / "src", self.tag, {"PATH": "/usr/bin"})
        run.assert_called_once()
        self.assertEqual(run.call_args.args[:2], ("git", "clone"))

    def test_reject_local_paths_in_bottle(self):
        receipt = self.dist / "receipt"
        receipt.write_text(str(Path.home() / "Library/Caches/Homebrew"))
        with tarfile.open(self.bottle, "w:gz") as archive:
            archive.add(receipt, "INSTALL_RECEIPT.json")
        with self.assertRaisesRegex(ValueError, "INSTALL_RECEIPT"):
            release.check_bottle(self.bottle)
