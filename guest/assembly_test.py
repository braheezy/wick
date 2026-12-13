"""Host-only workload checks. Run with python3 -B guest/assembly_test.py."""
from pathlib import Path
import tempfile
import unittest

from assembly_bench import edit, expected_mask, notification, verify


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

    def test_timestamp_preserving_and_atomic_edits(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            edit(root, 0)
            path = root / "a.s"
            before = path.stat()
            original = path.read_bytes()
            self.assertEqual(1, edit(root, 2))
            after = path.stat()
            self.assertEqual(before.st_mtime_ns, after.st_mtime_ns)
            self.assertEqual(before.st_size, after.st_size)
            self.assertEqual(before.st_ino, after.st_ino)
            self.assertNotEqual(original, path.read_bytes())
            self.assertEqual(1, edit(root, 7))
            self.assertNotEqual(after.st_ino, path.stat().st_ino)

    def test_notice_layout_and_faults(self):
        empty = bytes(32)
        self.assertEqual(b"D\x02\x03\x03" + bytes(28), notification(3, [1, 2, 1], empty))
        self.assertEqual(empty, notification(12, [1], empty))
        previous = notification(17, [1], empty)
        self.assertEqual(previous, notification(18, [2], previous))
        self.assertEqual(0, expected_mask(6, True))
        for step in (0, 1, 5, 10, 12, 15, 18, 20, 21, 22):
            self.assertEqual(15, expected_mask(step, True))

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
