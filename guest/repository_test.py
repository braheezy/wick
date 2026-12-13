"""Repository checks without Hypervisor.framework or Linux artifacts."""
import hashlib
from pathlib import Path
import tempfile
import unittest

import repository_bench as bench


class RepositoryTest(unittest.TestCase):
    def test_git_matches_independent_path_lists(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            bench.prepare(repo)
            for dirty in (False, True):
                if dirty:
                    bench.edit(repo)
                for op, args in bench.COMMANDS.items():
                    env = {"GIT_INDEX_FILE": str(repo.parent / "absent")} if op == "walk" else {}
                    result = bench.git(repo, *args, **env)
                    self.assertEqual(hashlib.sha256(result).hexdigest(), bench.expected(dirty, op))

    def test_incomplete_reordered_extra_and_stale(self):
        stamp = (0,) * 5
        rows = [(op, bench.expected(dirty, op), stamp, stamp)
                for dirty, _, op in bench.schedule()]
        for bad in (rows[:-1], rows[::-1], rows + rows[:1], rows[:-1] + [rows[22]]):
            with self.assertRaises(ValueError):
                bench.report("test", iter(bad))


if __name__ == "__main__":
    unittest.main()
