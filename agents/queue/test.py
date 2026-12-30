"""Exercise the real Git transitions with disposable repositories and fake CLIs."""
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from server import Queue, git


class QueueTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        self.root = home / "wick"
        self.root.mkdir()
        env = patch.dict(os.environ, PATH=str(home) + os.pathsep + os.environ["PATH"],
                         GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        env.start()
        self.addCleanup(env.stop)
        git(self.root, "init", "-b", "main")
        git(self.root, "config", "user.name", "Queue Test")
        git(self.root, "config", "user.email", "queue@example.invalid")
        (self.root / "agents").mkdir()
        (self.root / "agents/COMPAT.md").write_text("baseline\n")
        (self.root / "README.md").write_text("<!-- wick-compat:start -->old<!-- wick-compat:end -->\n")
        (self.root / "shared").write_text("initial\n")
        git(self.root, "add", ".")
        git(self.root, "commit", "-m", "initial")
        self.base = git(self.root, "rev-parse", "HEAD")
        for name, script in [("codex", """
echo "$@" >> "../$(basename "$PWD").args"
prompt=$(cat)
feature=$(echo "$prompt" | head -1 | awk '{print $NF}')
if echo "$prompt" | grep -q 'Resolve the current'; then
    echo resolved > shared
elif echo "$prompt" | grep -q 'Reviewer feedback: fix'; then
    echo revised > "$feature"
elif [ "$feature" = left ] || [ "$feature" = right ]; then
    echo "$feature" > shared
else
    echo "$feature" > "$feature"
fi
echo "$feature" > agents/COMPAT.md
echo "<!-- wick-compat:start -->$feature<!-- wick-compat:end -->" > README.md
while [ "$1" != "-o" ]; do shift; done
printf 'feat: %s\nTest notes\n' "$feature" > "$2"
"""), ("task", """
if [ "$1" = compat:generate ]; then echo generated > agents/COMPAT.md; fi
test ! -f ../fail
""")]:
            path = home / name
            path.write_text("#!/bin/sh\nset -eu\n" + script)
            path.chmod(0o700)
        self.queue = Queue(self.root)
        self.addCleanup(self.queue.guard.close)

    def wait(self, job, expected):
        for _ in range(300):
            if job["state"] not in ("Working", "Merging", "Queued", "Accepted"):
                break
            time.sleep(.05)
        self.assertEqual(job["state"], expected, job)

    def pair(self, batch):
        self.queue.action(dict(action="start", batch=batch, limit=2))
        a, b = self.queue.jobs.values()
        for job in (a, b):
            self.wait(job, "Review")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.base)
        self.accept(a)
        return b

    def accept(self, job, expected="Merged"):
        self.queue.action(dict(action="accept", id=job["id"], commit=job["commit"]))
        self.wait(job, expected)

    def test_generated(self):
        b = self.pair("one\ntwo\none")
        self.accept(b)
        self.assertEqual(git(self.root, "rev-list", "--count", "HEAD"), "3")
        self.assertTrue((self.root / "one").exists() and (self.root / "two").exists())
        self.assertFalse(Path(b["path"]).exists())
        self.assertIn("+two", json.loads(self.queue.snapshot(b["id"]))["diff"])

    def test_accept_in_click_order(self):
        self.queue.action(dict(action="start", batch="one\ntwo\nthree", limit=2))
        a, b, c = self.queue.jobs.values()
        for job in (a, b, c):
            self.wait(job, "Review")
        with self.queue.lock:
            for job in (b, c, a):
                self.queue.action(dict(action="accept", id=job["id"], commit=job["commit"]))
            self.queue.action(dict(action="withdraw", id=c["id"]))
        self.wait(b, "Merged")
        self.wait(a, "Merged")
        self.wait(c, "Review")
        self.assertEqual(git(self.root, "log", "-2", "--format=%s"), "feat: one\nfeat: two")

    def test_conflict(self):
        b = self.pair("left\nright")
        self.accept(b, "Conflict")
        self.assertEqual(b["error"], "Conflicts in shared")
        self.assertEqual(git(b["path"], "diff", "--name-only", "--diff-filter=U"), "shared")
        self.assertEqual((self.root / "shared").read_text(), "left\n")
        self.queue.action(dict(action="start", batch="pending", limit=0))
        self.queue.action(dict(action="retry", id=b["id"]))
        self.wait(b, "Review")
        self.assertEqual(list(self.queue.jobs.values())[-1]["state"], "Queued")
        self.assertEqual((self.root / "shared").read_text(), "left\n")
        self.accept(b)
        self.assertEqual((self.root / "shared").read_text(), "resolved\n")

    def test_manual_resolution(self):
        job = self.pair("left\nright")
        self.accept(job, "Conflict")
        job.update(state="Failed", error="BLOCKED")
        key = job["id"]
        tree = Path(job["path"])
        self.assertNotIn("resolution", json.loads(self.queue.snapshot(key))["jobs"][-1])
        (tree / "shared").write_text("manual fix\n")
        git(tree, "add", "shared")
        view = json.loads(self.queue.snapshot(key))
        self.assertIn("+manual fix", view["diff"])
        request = dict(action="resolved", id=key, resolution=view["jobs"][-1]["resolution"])
        (tree / "shared").write_text("updated fix\n")
        git(tree, "add", "shared")
        with self.assertRaises(ValueError):
            self.queue.action(request)
        request["resolution"] = json.loads(self.queue.snapshot(key))["jobs"][-1]["resolution"]
        self.queue.action(request)
        self.assertEqual(job["state"], "Review")
        self.assertFalse(job["conflict"])
        self.assertEqual((self.root / "shared").read_text(), "left\n")
        self.accept(job)
        self.assertEqual((self.root / "shared").read_text(), "updated fix\n")

    def test_dedicated_resolver(self):
        q = self.queue
        with patch.object(q, "work"):
            q.action(dict(action="start", batch="feature\nfirst\nsecond\nnext", limit=1))
            feature, a, b, pending = q.jobs.values()
            for job in (b, a):
                job.update(state="Conflict", conflict=True)
                q.action(dict(action="retry", id=job["id"]))
            self.assertEqual([j["state"] for j in q.jobs.values()],
                             ["Working", "Waiting", "Working", "Queued"])
            q.action(dict(action="cancelQueued", ids=[a["id"]]))
            self.assertEqual(a["state"], "Waiting")
            q.finish(feature, "Review")
            self.assertEqual(pending["state"], "Working")
            q.finish(b, "Review", conflict=False)
            self.assertEqual(a["state"], "Working")

    def test_batch_settings(self):
        self.queue.action(dict(action="start", batch="one", limit=0))
        self.queue.action(dict(action="start", batch="two", limit=1,
                               model="gpt-6.3-astra", effort="high"))
        a, b = self.queue.jobs.values()
        for job in (a, b):
            self.wait(job, "Review")
        self.queue.action(dict(action="retry", id=a["id"], feedback="fix"))
        self.wait(a, "Review")
        def calls(job):
            return (self.queue.home / (job["id"] + ".args")).read_text()
        self.assertEqual(calls(a).count("--model gpt-6.2-sol --effort medium"), 2)
        self.assertIn("--model gpt-6.3-astra --effort high", calls(b))
        with self.assertRaises(ValueError):
            self.queue.action(dict(action="start", batch="three", limit=1, effort="invalid"))

    def test_cancel_waiting_only(self):
        self.queue.action(dict(action="start", batch="one", limit=1))
        a, = self.queue.jobs.values()
        self.wait(a, "Review")
        self.queue.action(dict(action="start", batch="two\nthree", limit=0))
        self.queue.action(dict(action="retry", id=a["id"]))
        _, b, c = self.queue.jobs.values()
        self.queue.action(dict(action="cancelQueued", ids=[a["id"], b["id"]]))
        self.assertEqual([a["state"], b["state"], c["state"]], ["Review", "Skipped", "Queued"])
        self.assertEqual(self.queue.limit, 0)
        with self.queue.lock:
            self.queue.action(dict(action="start", batch="", limit=1))
            self.queue.action(dict(action="cancelQueued", ids=list(self.queue.jobs)))
            self.assertEqual(c["state"], "Working")
        self.wait(c, "Review")

    def test_guards(self):
        self.queue.action(dict(action="start", batch="one", limit=0))
        job, = self.queue.jobs.values()
        self.assertEqual(job["state"], "Queued")
        self.queue.action(dict(action="start", batch="", limit=1))
        self.wait(job, "Review")
        old = job["commit"]
        self.queue.action(dict(action="retry", id=job["id"], feedback="fix"))
        self.wait(job, "Review")
        with self.assertRaises(ValueError):
            self.queue.action(dict(action="accept", id=job["id"], commit=old))
        dirty = self.root / "local"
        dirty.touch()
        with self.assertRaises(ValueError):
            self.accept(job)
        dirty.unlink()
        (self.queue.home / "fail").touch()
        self.accept(job)

    def test_manual_check(self):
        def check(expected):
            with self.queue.lock:
                self.queue.action(dict(action="check"))
                with self.assertRaises(ValueError):
                    self.queue.action(dict(action="check"))
            for _ in range(100):
                result = json.loads(self.queue.snapshot(""))["check"]
                if result["state"] != "Running":
                    break
                time.sleep(.05)
            self.assertEqual(result["state"], expected, result)
            self.assertEqual(result["sha"], self.base)

        fail = self.root.parent / "fail"
        fail.touch()
        check("Failed")
        fail.unlink()
        check("Passed")
        git(self.root, "commit", "--allow-empty", "-m", "advance")
        self.assertEqual(json.loads(self.queue.snapshot(""))["check"]["state"], "Stale")


if __name__ == "__main__":
    unittest.main()
