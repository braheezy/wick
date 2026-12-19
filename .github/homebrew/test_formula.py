"""Offline checks for the two release phases and the first tap update."""
import unittest

from formula import render


class FormulaTest(unittest.TestCase):
    source = '''class Wick < Formula
  license "Apache-2.0"
  head "https://github.com/braheezy/wisp.git", branch: "main"

  resource "zig" do
    url "https://ziglang.org/toolchain"
  end
end
'''
    revision = "a" * 40
    asset = "wick-0.1.0.arm64_sequoia.bottle.tar.gz"

    def test_first_release_and_retry(self):
        args = ("v0.1.0", self.revision, self.asset, "b" * 64)
        first = render(self.source, *args)
        self.assertEqual(render(first, *args), first)
        self.assertIn('sha256 arm64_sequoia: "' + "b" * 64 + '"', first)
        build = render(first, "v0.2.0", self.revision)
        self.assertNotIn("bottle do", build)
        self.assertNotIn("0.1.0", build)
        self.assertIn('url "https://ziglang.org/toolchain"', build)
        with self.assertRaises(ValueError):
            render(first, "v0.0.1", self.revision)

    def test_local_bottle_to_first_public_release(self):
        source = render(self.source, "v0.0.0", self.revision,
                        self.asset.replace("0.1.0", "0.0.0"), "a" * 64)
        local = source.replace('tag: "v0.0.0", ', '').replace(
            "https://github.com/braheezy/wisp/releases/download/v0.0.0", "file:///tmp/Bottles")
        published = render(local, "v0.1.0", self.revision, self.asset, "b" * 64)
        self.assertNotIn("file://", published)
        self.assertEqual(published.count("bottle do"), 1)
        self.assertIn("releases/download/v0.1.0", published)

    def test_invalid_assets(self):
        for name, digest in [(self.asset, "bad"), ("other.tar.gz", "b" * 64),
                             (self.asset.replace("arm64", "x86_64"), "b" * 64)]:
            with self.assertRaises(ValueError):
                render(self.source, "v0.1.0", self.revision, name, digest)


if __name__ == "__main__":
    unittest.main()
