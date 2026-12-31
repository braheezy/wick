"""Exercise the real Git transitions with disposable repositories and fake CLIs."""
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

from server import Queue, feature_prompt, git, session_id, task_key, work_key, worker_command, worker_error


class WorkerCommandTest(unittest.TestCase):
    def test_worker_and_resolver_return_to_review_without_verification(self):
        for conflict in (False, True):
            with self.subTest(conflict=conflict), tempfile.TemporaryDirectory() as tmp:
                q = Queue(Path(tmp) / "repo")
                self.addCleanup(q.guard.close)
                job = dict(id="feature", title="feature: ssh", path=tmp, base="base",
                           conflict=conflict, unverified=conflict, cancelled=False,
                           model="test", effort="medium", session="existing")
                q.finish = Mock()
                q.verify_worktree = Mock()

                def reply(*args, **kwargs):
                    prefix = "" if conflict else "REVIEW_UNVERIFIED\n"
                    (q.home / "feature.txt").write_text(prefix + "feat: ssh\nNotes")

                def simulate(tree, command, *args):
                    if command == "rev-parse":
                        return "base"
                    return "changed" if "--name-only" in args else ""

                with patch("server.git", side_effect=simulate), patch("server.subprocess.Popen") as agent, \
                        patch("server.subprocess.run") as run:
                    agent.return_value.communicate.side_effect = reply
                    agent.return_value.returncode = 0
                    q.work(job)
                    self.assertEqual(q.finish.call_args.args[1], "Review")
                    self.assertTrue(q.finish.call_args.kwargs["unverified"])
                    q.verify_worktree.assert_not_called()
                    commands = [call.args[0] for call in run.call_args_list]
                    self.assertEqual(commands, [["task", "compat:generate"]] if conflict else [])

    def test_clean_rebase_and_accept_use_only_git(self):
        for approved in (False, True):
            with self.subTest(approved=approved), tempfile.TemporaryDirectory() as tmp:
                queue = Queue(Path(tmp) / "repo")
                self.addCleanup(queue.guard.close)
                job = dict(id="feature", path=tmp, base="old", commit="feature",
                           unverified=True, offline="feature")
                queue.finish = Mock()
                queue.verify_worktree = Mock()
                revisions = {"HEAD": "feature", "HEAD^": "old"}

                def simulate(tree, command, *args):
                    if command == "rev-parse":
                        return revisions[args[0]]
                    if command == "commit":
                        revisions.update({"HEAD": "rebased", "HEAD^": "new"})
                    return ""

                with patch("server.git", side_effect=simulate) as commands, \
                        patch("server.clean_main", return_value="new"), patch("server.subprocess.run") as run:
                    if approved:
                        queue.land(job)
                        commands.assert_any_call(queue.root, "merge", "--ff-only", "rebased")
                        queue.finish.assert_called_once_with(job, "Merged")
                    else:
                        queue.rebase(job, "new")
                        queue.finish.assert_called_once_with(job, "Review", error="")
                    self.assertEqual(job["commit"], "rebased")
                    self.assertNotEqual(job["offline"], job["commit"])
                    self.assertTrue(job["unverified"])
                    queue.verify_worktree.assert_not_called()
                    run.assert_not_called()

    def test_feature_prompt_requests_targeted_tests(self):
        prompt = feature_prompt("feature: ssh", ["docker build --ssh"])
        self.assertIn("only focused regression tests", prompt)
        self.assertNotIn("task compat:check", prompt)

    def test_auto_rebase_default_and_restart(self):
        with tempfile.TemporaryDirectory() as tmp:
            for expected in (True, False, True):
                queue = Queue(Path(tmp) / "repo")
                with queue.guard:
                    self.assertEqual(queue.limit, 0)
                    self.assertEqual(queue.auto_rebase, expected)
                    queue.action(dict(action="start", batch="", limit=2))
                    self.assertEqual(queue.auto_rebase, expected)
                    queue.action(dict(action="autoRebase", enabled=not expected))

    def test_evidence_recovery_requires_passing_checks(self):
        def git_result(tree, *args):
            if args[0] == "rev-parse":
                return "base" if not committed else "resolved"
            if args[0] == "commit":
                committed.append(args)
            if args[0] == "diff" and "--name-only" in args and "--diff-filter=ACMR" not in args:
                if "--cached" in args or "src/wick/compose/compare.py" in args:
                    return "src/wick/compose/compare.py"
            return ""

        with tempfile.TemporaryDirectory() as tmp, patch("server.git", side_effect=git_result), \
                patch("server.subprocess.run") as run:
            q = Queue(Path(tmp) / "repo")
            self.addCleanup(q.guard.close)
            q.finish = Mock()
            job = dict(id="digest", path=tmp, base="base", subject="feat: digest")
            committed = []
            run.side_effect = RuntimeError("parity failed")
            q.verify_worktree(job, True)
            self.assertEqual(q.finish.call_args.args[1], "Failed")
            self.assertFalse(committed)
            run.reset_mock()
            run.side_effect = None
            q.verify_worktree(job, True)
            commands = [call.args[0] for call in run.call_args_list]
            self.assertIn("--record", commands[2])
            self.assertEqual(commands[-1], ("zig", "build", "check", "wick-compat-check"))
            self.assertNotIn(("task", "compat:check"), commands)
            self.assertEqual(len(committed), 1)
            q.finish.assert_called_with(job, "Review", commit="resolved", offline="resolved",
                                        conflict=False, error="")

    def test_restore_resolved_reviews(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / ".repo-compat-queue"
            home.mkdir()
            review = dict(state="Review", conflict=False, unverified=True,
                          session="existing", title="SSH", error="Conflicts in catalog")
            jobs = dict(ssh=review, failed=dict(review, error="Worktree changed."))
            (home / "queue.json").write_text(json.dumps(jobs))
            queue = Queue(Path(tmp) / "repo")
            self.addCleanup(queue.guard.close)
            self.assertEqual(queue.jobs["ssh"]["error"], "")
            self.assertTrue(queue.jobs["ssh"]["unverified"])
            self.assertEqual(queue.jobs["failed"]["error"], "Worktree changed.")

    def test_resume_omits_fresh_only_switches(self):
        job = dict(model="gpt-6.2-sol", effort="medium")
        fresh = worker_command(job, "result")
        self.assertIn("--no-subagents", fresh)
        self.assertNotIn("resume", fresh)
        job["session"] = "12345678-1234-1234-1234-123456789abc"
        resumed = worker_command(job, "result")
        self.assertIn("resume", resumed)
        self.assertNotIn("--no-subagents", resumed)
        self.assertNotIn("--subagents", resumed)
        self.assertEqual(resumed[-2:], [job["session"], "-"])
        self.assertEqual(resumed[2:4], ["--sandbox", "workspace-write"])

    def test_only_current_startup_error_is_shown(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "job.log"
            previous = b"Error: previous attempt\n"
            log.write_bytes(previous + b"Error: fresh prompt required\n")
            self.assertEqual(worker_error(log, len(previous), 1), "Codex exited 1. fresh prompt required")
            log.write_bytes(previous + b"OpenAI Codex v0.180.0\nError: in prompt\n")
            self.assertEqual(worker_error(log, len(previous), 1), "Codex exited 1. See log.")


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
        for name, script in [("zig", "exit 0\n"), ("codex", """
echo "$@" >> "../$(basename "$PWD").args"
printf 'OpenAI Codex v0.180.0\n--------\nworkdir: %s\nmodel: fake\nsession id: 12345678-1234-1234-1234-123456789abc\n--------\n' "$PWD"
prompt=$(cat)
feature=$(echo "$prompt" | head -1 | awk '{print $NF}')
if [ "$feature" = covered ]; then
    while [ "$1" != "-o" ]; do shift; done
    printf 'ALREADY_SUPPORTED\nExisting regression covers the workflow.\n' > "$2"
    exit 0
fi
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
if [ "$feature" = unverified ]; then
    printf 'REVIEW_UNVERIFIED\nfeat: ready\nKernel unavailable\n' > "$2"
    exit 0
fi
if [ "$feature" = incomplete ]; then
    printf 'BLOCKED\nImplementation missing\n' > "$2"
    exit 0
fi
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
            with self.queue.lock:
                if job["state"] not in ("Working", "Merging", "Queued", "Accepted", "Rebasing", "Waiting", "Verifying"):
                    break
            time.sleep(.05)
        self.assertEqual(job["state"], expected, job)

    def pair(self, batch, auto=True):
        self.queue.action(dict(action="start", batch=batch, limit=2))
        a, b = self.queue.jobs.values()
        for job in (a, b):
            self.wait(job, "Review")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.base)
        self.queue.action(dict(action="autoRebase", enabled=auto))
        self.accept(a)
        if auto:
            self.wait(b, "Review")
            self.assertEqual(b["base"], a["commit"])
            self.assertEqual(b["target"], a["commit"])
        return b

    def accept(self, job, expected="Merged"):
        self.queue.action(dict(action="accept", id=job["id"], commit=job["commit"]))
        self.wait(job, expected)

    def test_model_runner_is_out_of_scope(self):
        q = self.queue
        q.gaps = []
        (self.root / "agents/COMPAT.md").write_text(
            "<summary>Compose 5.8.1 commands and flags</summary>\n"
            "<summary>config — 0 of 2 flags accepted</summary>\n"
            "**Unsupported**\n\n`--models`, `--variables`\n")
        git(self.root, "commit", "-am", "old inventory")
        view = json.loads(q.snapshot(""))
        self.assertNotIn("docker compose config --models", view["families"])
        self.assertEqual(view["gaps"], ["feature: variables"])
        q.jobs["old"] = dict(title="feature: models", state="Queued")
        q.action(dict(action="start", batch="docker model run\ndocker compose config --models\n"
                      "feature: models\ndocker compose config --variables", limit=0))
        self.assertEqual(q.jobs["old"]["state"], "Skipped")
        self.assertEqual([j["title"] for j in q.jobs.values() if j["state"] == "Queued"],
                         ["docker compose config --variables"])

    def test_attestations(self):
        q = self.queue
        q.action(dict(action="start", limit=0, batch="feature: provenance\nfeature: sbom\n"
                      "docker build --attest\ndocker compose build --push\ndocker buildx bake --sbom"))
        job, = q.jobs.values()
        self.assertEqual(work_key(job["title"]), "feature: attestations")
        prompt = feature_prompt(job["title"], job["scope"])
        for path in ("docker build --attest", "docker buildx bake --provenance",
                     "docker compose build --sbom", "docker compose build --push"):
            self.assertIn(path, prompt)
        self.assertNotEqual(work_key("docker push"), work_key(job["title"]))
        q.jobs["legacy"] = dict(title="feature: sbom", state="Queued", retry_from="Failed")
        q.schedule()
        self.assertEqual(q.jobs["legacy"]["state"], "Skipped")

    def test_resume_and_unverified_review(self):
        q = self.queue
        q.action(dict(action="start", limit=2, batch="incomplete\nunverified"))
        failed, ready = q.jobs.values()
        self.wait(failed, "Failed")
        self.wait(ready, "Review")
        self.assertTrue(ready["unverified"])
        self.assertIsNone(ready.get("offline"))
        self.assertEqual(ready["notes"], "Kernel unavailable")
        self.assertEqual(git(ready["path"], "log", "-1", "--format=%B"), "feat: ready")
        self.assertNotIn("commit", failed)
        log = q.home / (failed["id"] + ".log")
        self.assertIsNone(session_id(log, self.root))
        self.assertEqual(session_id(log, failed["path"]), "12345678-1234-1234-1234-123456789abc")
        q.action(dict(action="retry", id=failed["id"]))
        self.wait(failed, "Failed")
        q.action(dict(action="retry", id=failed["id"], fresh=True))
        self.wait(failed, "Failed")
        calls = (q.home / (failed["id"] + ".args")).read_text().splitlines()
        self.assertEqual(len(calls), 3)
        self.assertIn(" resume ", calls[1])
        self.assertTrue(calls[1].endswith("12345678-1234-1234-1234-123456789abc -"))
        self.assertNotIn(" resume ", calls[2])

    def test_feature_batch(self):
        q = self.queue
        titles = ["docker container run -a", "docker run --attach", "docker compose up --attach",
                  "docker start --attach", "feature: attach", "docker attach --sig-proxy",
                  "docker container attach --detach-keys", "docker create --attach"]
        q.action(dict(action="start", batch="\n".join(titles), limit=0))
        q.action(dict(action="start", batch="docker compose up --no-attach", limit=0))
        job, = q.jobs.values()
        prompt = feature_prompt(job["title"], job["scope"])
        for title in titles:
            if not title.startswith("feature:"):
                self.assertIn(title, prompt)
        self.assertNotIn("docker network create --attachable", prompt)
        self.assertEqual(task_key("docker container list -n"), "docker ps --last")
        self.assertEqual(work_key("docker create --dns"), work_key("docker run --dns-opt"))
        self.assertNotEqual(work_key("docker run --attach"), work_key("docker run --detach"))
        self.assertNotEqual(work_key("docker run --attach fails on EOF"), work_key("docker run --attach"))

    def test_existing_alias_and_sibling(self):
        q = self.queue
        q.action(dict(action="start", batch="docker container attach --sig-proxy", limit=0))
        original, = q.jobs.values()
        original.update(state="Merged")
        q.action(dict(action="start", batch="docker attach --sig-proxy\ndocker run --attach", limit=0))
        self.assertEqual(len(q.jobs), 2)
        q.jobs["old"] = dict(title="docker container run -a", state="Queued")
        q.schedule()
        self.assertEqual(q.jobs["old"]["state"], "Skipped")
        self.assertEqual(original["state"], "Merged")

    def test_already_supported(self):
        q = self.queue
        q.action(dict(action="start", batch="covered", limit=1))
        job, = q.jobs.values()
        self.wait(job, "Covered")
        self.assertNotIn("commit", job)
        self.assertFalse(Path(job["path"]).exists())
        self.assertIn("Existing regression", job["notes"])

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
        self.assertFalse(b["conflict"])
        self.assertFalse(b.get("error"))
        self.assertEqual((Path(b["path"]) / "shared").read_text(), "resolved\n")
        self.assertEqual((self.root / "shared").read_text(), "left\n")
        self.accept(b)
        self.assertEqual((self.root / "shared").read_text(), "resolved\n")

    def test_approval_does_not_survive_agent_resolution(self):
        q = self.queue
        q.action(dict(action="start", batch="left\nright", limit=2))
        a, b = q.jobs.values()
        self.wait(a, "Review")
        self.wait(b, "Review")
        with q.lock:
            for job in (a, b):
                q.action(dict(action="accept", id=job["id"], commit=job["commit"]))
        self.wait(a, "Merged")
        self.wait(b, "Review")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), a["commit"])
        self.assertEqual((Path(b["path"]) / "shared").read_text(), "resolved\n")

    def test_rebase_preserves_local_edits(self):
        q = self.queue
        q.action(dict(action="start", batch="one", limit=1))
        job, = q.jobs.values()
        self.wait(job, "Review")
        tree = Path(job["path"])
        (tree / "shared").write_text("local changes\n")
        git(self.root, "commit", "--allow-empty", "-m", "advance")
        q.refresh_reviews()
        self.wait(job, "Failed")
        self.assertEqual((tree / "shared").read_text(), "local changes\n")
        self.assertEqual(git(tree, "rev-parse", "HEAD"), job["commit"])

    def test_manual_resolution(self):
        job = self.pair("left\nright", auto=False)
        self.accept(job, "Conflict")
        self.assertEqual(job["error"], "Conflicts in shared")
        self.assertEqual(git(job["path"], "diff", "--name-only", "--diff-filter=U"), "shared")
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
            self.assertEqual(a["state"], "Working")
            self.assertEqual(pending["state"], "Queued")
            q.finish(b, "Review", conflict=False)
            self.assertEqual(pending["state"], "Working")
            self.assertEqual(a["state"], "Working")

    def test_resolvers_can_use_free_workers(self):
        q = self.queue
        with patch.object(q, "work"):
            q.action(dict(action="start", batch="a\nb\nc\nd", limit=0))
            for job in q.jobs.values():
                job.update(state="Conflict", conflict=True)
                q.action(dict(action="retry", id=job["id"]))
            q.action(dict(action="start", batch="", limit=2))
            self.assertEqual([j["state"] for j in q.jobs.values()],
                             ["Working", "Working", "Working", "Waiting"])

    def test_external_main_change(self):
        q = self.queue
        q.action(dict(action="start", batch="one", limit=1))
        job, = q.jobs.values()
        self.wait(job, "Review")
        old = job["commit"]
        git(self.root, "commit", "--allow-empty", "-m", "external")
        with q.lock:
            q.refresh_reviews()
            self.assertEqual(job["state"], "Rebasing")
            self.assertEqual(job["target"], git(self.root, "rev-parse", "HEAD"))
        self.wait(job, "Review")
        self.assertNotEqual(job["commit"], old)
        with self.assertRaises(ValueError):
            q.action(dict(action="accept", id=job["id"], commit=old))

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
