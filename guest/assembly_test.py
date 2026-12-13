"""Host-only workload checks. Run with python3 -B guest/assembly_test.py."""
from pathlib import Path
import tempfile
import unittest

from assembly_bench import edit, verify


class AssemblyTests(unittest.TestCase):
    def test_edit_cycle(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            edit(root, 0)
            original = {p.name: p.read_bytes() for p in root.iterdir()}
            edit(root, 1)
            self.assertEqual(original, {p.name: p.read_bytes() for p in root.iterdir()})
            edit(root, 2)
            self.assertNotEqual(original["a.s"], (root / "a.s").read_bytes())
            edit(root, 3)
            self.assertFalse((root / "b.s").exists())
            self.assertEqual(original["b.s"], (root / "moved.s").read_bytes())
            edit(root, 4)
            self.assertFalse((root / "value.h").exists())
            edit(root, 5)
            self.assertNotEqual(original["value.h"], (root / "value.h").read_bytes())
            for step in range(6, 11):
                edit(root, step)
            self.assertEqual(original["b.s"], (root / "b.s").read_bytes())
            self.assertFalse((root / "moved.s").exists())

    def test_generation_status_attempts_and_output_are_all_required(self):
        digest = "a" * 64
        expected = (0, 1, digest)
        line = "[ 0.1] object 2 0 1 " + digest
        self.assertEqual(1, verify(line, 2, expected))
        for bad in (line[:-1], line + "0", line.replace("2 0 1", "1 0 1"),
                    line.replace("2 0 1", "2 1 1"), line.replace("2 0 1", "2 0 0"),
                    line[:-1] + "b"):
            with self.assertRaises(RuntimeError):
                verify(bad, 2, expected)

    def test_failure_cannot_publish_cached_output(self):
        expected = (1, 1, "0" * 64)
        line = "[ 0.1] object 4 1 1 "
        self.assertEqual(1, verify(line + "0" * 64, 4, expected))
        with self.assertRaises(RuntimeError):
            verify(line + "a" * 64, 4, expected)


if __name__ == "__main__":
    unittest.main()
