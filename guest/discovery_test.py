"""Host-only recovery and ownership checks. Run with python3 -B guest/discovery_test.py."""

import os
from pathlib import Path
import tempfile
import unittest

from discovery import Detector, LIMIT, RootChanged
from editor import edit, save
from incremental_bench import populate


class DetectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve() / "source"
        self.root.mkdir()
        populate(self.root)

    def test_rearm_after_atomic_save_and_history_loss(self):
        with Detector(self.root, "kqueue") as detector:
            detector.reconcile()
            self.assertEqual(len(detector.watches), LIMIT)
            for revision in (101, 102):
                save(self.root / "pkg0", 0, bytes([revision]) * 128)
                changed, full, events = detector.reconcile()
                self.assertEqual(changed, [0])
                self.assertFalse(full)
                self.assertGreater(events, 0)
            detector.drop()
            edit(self.root, 1)
            self.assertEqual(detector.reconcile(), ([78], True, 0))
            self.assertEqual(len(detector.watches), LIMIT)
            edit(self.root, 18)
            self.assertTrue(detector.reconcile()[1])
            save(self.root / "pkg2", 2, bytes(128))
            changed, full, events = detector.reconcile()
            self.assertEqual(changed, [28])
            self.assertFalse(full)
            self.assertGreater(events, 0)
        self.assertIsNone(detector.queue)
        self.assertFalse(detector.watches)

    def test_reconciliation_after_silently_consumed_events(self):
        with Detector(self.root, "kqueue") as detector:
            detector.reconcile()
            edit(self.root, 1)
            self.assertTrue(detector.drain())
            self.assertEqual(detector.reconcile()[0], [78])

    def test_partial_registration_cleans_up_and_rejects_symlinks(self):
        outside = self.root.parent / "outside"
        outside.write_bytes(bytes(128))
        target = self.root / "pkg7/part5"
        target.unlink()
        target.symlink_to(outside)
        with self.assertRaises(OSError):
            with Detector(self.root, "kqueue") as detector:
                detector.reconcile()
        self.assertFalse(detector.watches)
        self.assertIsNone(detector.queue)
        with self.assertRaises(OSError):
            os.fstat(detector.fd)

    def test_replaced_root_stops_reconciliation(self):
        for mode in ("scan", "kqueue"):
            with Detector(self.root, mode) as detector:
                detector.reconcile()
                edit(self.root, 21)
                with self.assertRaises(RootChanged):
                    detector.reconcile()
                (self.root / "sentinel").unlink()
                self.root.rmdir()
                self.root.with_name("displaced").rename(self.root)


if __name__ == "__main__":
    unittest.main()
