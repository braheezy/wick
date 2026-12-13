"""Host-only workload checks. Run with python3 -B guest/assembly_test.py."""
from pathlib import Path
import tempfile
import assembly_bench as assembly
import unittest
from unittest.mock import patch

from assembly_observer import Observer, MAX_ATTEMPTS
from discovery import RootChanged

from assembly_bench import discarded_units, conflicts, edit, inject, expected_mask, notification, rebuilt, verify


class AssemblyTests(unittest.TestCase):
    def test_delay_keeps_publication_uncommitted(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            edit(root, 0, graph=True)
            for mode in ("delayed", "parkdelay"):
                def during_delay(seconds):
                    self.assertEqual(seconds, .008)
                    self.assertEqual((root / ".epoch").read_bytes(), bytes([41]))

                with patch.object(assembly.time, "sleep", side_effect=during_delay) as sleep:
                    inject(root, 5, 0, revert=True, batch=mode)
                    sleep.assert_called_once()
                    self.assertEqual((root / ".epoch").read_bytes()[0], 42)

    def test_retry_batch_rejects_write_during_preparation(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            edit(root, 0, graph=True)
            assembly.epoch(root, 17)
            read = assembly.read_input

            def concurrent_read(path):
                if path.name == "extra48.s":
                    (root / "a.s").write_text("changed after packing")
                    assembly.epoch(root, 19)
                return read(path)

            with patch.object(assembly, "read_input", concurrent_read):
                with self.assertRaisesRegex(RuntimeError, "writer changed"):
                    assembly.prepare_batch(root, 18)
            self.assertFalse((root / ".retry").exists())
            self.assertEqual((root / ".epoch").read_bytes(), bytes([19]))

    def test_retry_batch_bound_and_missing_header(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            edit(root, 0, graph=True)
            assembly.epoch(root, 17)
            (root / "value.h").unlink()
            (root / "b.s").rename(root / "moved.s")
            key, size = assembly.prepare_batch(root, 18)
            data = (root / ".retry").read_bytes()
            self.assertEqual(data[:4], b"B1\x12\x01")
            self.assertEqual(len(key), 32)
            self.assertEqual(size, len(data))
            for name in ("extra0.s", "extra1.s"):
                (root / name).write_bytes(b"x" * 8192)
            self.assertEqual(assembly.prepare_batch(root, 18), (b"", 0))

    def test_selective_retries_and_reverted_inputs(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for step in range(17):
                if step in (13, 16):
                    path = root / ("value.h" if step == 13 else "a.s")
                    original = path.read_bytes()
                edit(root, step, graph=True, recovery=True, stress=True)
                for attempt in range(conflicts(step)):
                    inject(root, step, attempt, revert=True)
                if step in (13, 16):
                    self.assertEqual(original, path.read_bytes())
            header = (1 << 2) | sum(1 << i for i in range(92, 99))
            self.assertEqual(header, rebuilt(13, True, True, True))
            self.assertEqual(header | 1, rebuilt(14, True, True, True))
            self.assertEqual(header | 2, rebuilt(8, True, True, True))
            self.assertEqual(0, discarded_units(16, 0, True))
            self.assertEqual(1, discarded_units(16, 1, True))
            self.assertEqual(1, discarded_units(16, 2, True))
            self.assertEqual((1 << 99) - 1, rebuilt(17, True, True, True))

    def test_concurrent_graph_and_retry_limit(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            versions = []
            for step in range(23):
                edit(root, step, graph=True, recovery=True, stress=True)
                for attempt in range(conflicts(step)):
                    old = (root / "a.s").stat().st_ino
                    inject(root, step, attempt)
                    version, = (root / ".epoch").read_bytes()
                    versions.append(version)
                    self.assertEqual(version, step * 8 + 2 * (attempt + 1))
                    if step in (5, 12):
                        self.assertNotEqual(old, (root / "a.s").stat().st_ino)
                    else:
                        self.assertEqual(old, (root / "a.s").stat().st_ino)
                self.assertEqual((root / "value.h").exists(), step not in (3, 4, 8, 14, 19))
            self.assertEqual(11, len(set(versions)))
            with self.assertRaises(RuntimeError):
                inject(root, 16, 3)
            self.assertEqual((1 << 99) - 1, rebuilt(17, recovery=True, stress=True))

    def test_repeated_failure_and_loss(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for step in range(16):
                edit(root, step, graph=True, recovery=True)
                self.assertEqual((root / "value.h").exists(), step not in (3, 4, 9, 13, 14))
                if step in (4, 14):
                    self.assertIn(f"${step},", (root / "a.s").read_text())
                    self.assertEqual(rebuilt(5) | 1, rebuilt(step, recovery=True))
                    self.assertEqual(1, expected_mask(step, True, True, True))
                    self.assertEqual(15, expected_mask(step, True, True, False))
            self.assertEqual(8, expected_mask(5, True, True, True))
            self.assertEqual(15, expected_mask(15, True, True, True))

    def test_shared_graph(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            edit(root, 0, graph=True)
            self.assertEqual(len(list(root.iterdir())), 100)
            units = ["a.s", "b.s", "c.s"] + [f"extra{i}.s" for i in range(96)]
            dependencies = sum(1 << i for i, name in enumerate(units)
                               if b"value.h" in (root / name).read_bytes())
            self.assertEqual(dependencies, rebuilt(4))
            self.assertEqual(dependencies, rebuilt(5))
            for step in (2, 7, 12, 17, 22):
                before = [(root / name).read_bytes() for name in units]
                edit(root, step, graph=True)
                changes = sum(1 << i for i, name in enumerate(units)
                              if before[i] != (root / name).read_bytes())
                self.assertEqual(changes | (2 if step == 22 else 0), rebuilt(step))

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


class ObserverTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        edit(self.root, 0)
        self.detector = Observer(self.root)
        self.addCleanup(self.detector.__exit__)
        self.assertEqual((15, True, 0), self.detector.reconcile())

    def test_observe_changes_without_editor_masks(self):
        for step in range(1, 21):
            edit(self.root, step)
            mask, full, retries = self.detector.reconcile()
            self.assertEqual((0, 1, 2, 8, 8)[(step - 1) % 5], mask)
            self.assertFalse(full)
            self.assertEqual(0, retries)
            self.assertLessEqual(len(self.detector.watches), 5)
            self.assertEqual((0, False, 0), self.detector.reconcile())
            self.assertEqual(0, self.detector.hashed)

    def test_lost_history_reopens_and_hashes_every_input(self):
        edit(self.root, 2)
        self.detector.drop()
        self.assertEqual((1, True, 0), self.detector.reconcile())
        self.assertEqual(4, self.detector.hashed)
        self.assertEqual(5, len(self.detector.watches))

    def test_mid_pass_rename_retries_both_edits(self):
        edit(self.root, 2)
        result = self.detector.reconcile(lambda: edit(self.root, 3))
        self.assertEqual((3, True, 1), result)
        self.assertEqual((0, False, 0), self.detector.reconcile())

    def test_recreation_after_last_stat_forces_retry(self):
        edit(self.root, 4)
        self.detector.reconcile()
        check = self.detector.check_root
        checks = 0

        def recreate():
            nonlocal checks
            check()
            checks += 1
            if checks == 2:
                edit(self.root, 5)

        with patch.object(self.detector, "check_root", recreate):
            self.assertEqual((8, True, 1), self.detector.reconcile())

    def test_retry_exhaustion_preserves_baseline(self):
        before = self.detector.baseline
        edit(self.root, 7)
        with patch.object(self.detector, "stable", return_value=False) as check:
            with self.assertRaisesRegex(RuntimeError, "did not stabilize"):
                self.detector.reconcile()
        self.assertEqual(MAX_ATTEMPTS, check.call_count)
        self.assertIs(before, self.detector.baseline)
        self.assertEqual({}, self.detector.watches)
        self.assertEqual((1, True, 0), self.detector.reconcile())

    def test_reject_symlink_and_root_replacement(self):
        path = self.root / "a.s"
        path.unlink()
        path.symlink_to("b.s")
        with self.assertRaises(OSError):
            self.detector.reconcile()
        # Move the anchored directory inside a second disposable directory.
        with tempfile.TemporaryDirectory() as folder:
            moved = Path(folder) / "old"
            self.root.rename(moved)
            self.root.mkdir()
            with self.assertRaises(RootChanged):
                self.detector.reconcile()


if __name__ == "__main__":
    unittest.main()
