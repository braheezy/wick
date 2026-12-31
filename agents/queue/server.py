"""Local, single-user compatibility review queue. Run with task compat:queue."""
import fcntl
import hashlib
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import subprocess
import sys
import threading
import time

HERE = Path(__file__).resolve().parent
CONFIG = json.loads((HERE / "config.json").read_text())
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT))
from src.wick.compat.handlers import COMPOSE, DOCKER, REDIRECT
from src.wick.compat.policy import EXCLUDED_COMPOSE_FLAGS

GENERATED = {"agents/COMPAT.md", "src/wick/compat/flags.zig", "src/wick/compat/compose/flags.zig"}
PRIORITY = """docker container ls --last
docker compose logs --since
docker image ls --digests
docker compose up --wait-timeout
docker network ls --no-trunc
docker compose config --output
docker container run --cidfile
docker compose ps --filter
docker image pull --platform
docker compose run --volume
docker container exec --detach
docker compose start --wait""".splitlines()


def task_keys():
    """Group equivalent CLI entry points without conflating different commands."""
    keys = {}
    for prefix, filename in (("docker ", "commands.json"), ("docker compose ", "compose/commands.json")):
        rows = json.loads((ROOT / "src/wick/compat" / filename).read_text())
        for command, row in rows.items():
            path = command.removeprefix(prefix)
            target = prefix + REDIRECT.get(path, path) if prefix == "docker " and command != "docker" else command
            parent = command.rpartition(" ")[0]
            for spelling in [command, *(parent + " " + a for a in row["aliases"] or [])]:
                keys[spelling] = target
                for name, flag in row["flags"].items():
                    key = target + " --" + name
                    keys[spelling + " --" + name] = key
                    if flag["short"]:
                        keys[spelling + " -" + flag["short"]] = key
    # Docker's build entry points delegate these options to Buildx.
    buildx = json.loads((ROOT / "src/wick/compat/buildx.json").read_text())["commands"]
    for command in ("docker buildx build", "docker buildx bake"):
        for flag in buildx[command]["flags"]:
            if flag not in FAMILIES["attestations"]:
                continue
            target = command + " --" + flag
            keys[target] = target
            if command == "docker buildx build":
                for alias in ("docker build", "docker builder build", "docker image build"):
                    keys[alias + " --" + flag] = target
    return keys


FAMILIES = json.loads((HERE / "features.json").read_text())
TASK_KEYS = task_keys()
ALIASES = {k: v for k, v in TASK_KEYS.items() if k != v}


def task_key(title):
    return TASK_KEYS.get(" ".join(title.split()), title)


def excluded(title):
    key = " ".join(title.split()).removeprefix("feature: ")
    if key == "docker model" or key.startswith("docker model "):
        return True
    if key.startswith("docker compose "):
        key = key.rpartition(" --")[2].partition("=")[0]
    return key.removeprefix("--") in EXCLUDED_COMPOSE_FLAGS


def feature_catalog():
    names = {}
    for family, flags in FAMILIES.items():
        for flag in flags:
            if flag in names:
                raise ValueError(f"Duplicate feature mapping for --{flag}")
            names[flag] = family
    routes = {"docker " + c for c in DOCKER} | {"docker compose " + c for c in COMPOSE}
    routes.update(("docker attach", "docker compose attach", "docker compose",
                   "docker buildx build", "docker buildx bake"))
    features = {}
    for key in sorted(set(TASK_KEYS.values())):
        if excluded(key):
            continue
        command, sep, flag = key.partition(" --")
        if command in ("docker attach", "docker compose attach"):
            family = "attach"
        elif sep and command in routes:
            family = names.get(flag, flag)
        else:
            continue
        features.setdefault(family, []).append(key)
    return features, names


FEATURES, FLAG_FAMILY = feature_catalog()
BY_PATH = {path: name for name, paths in FEATURES.items() for path in paths}


def family_of(title):
    key = task_key(title)
    name = key.removeprefix("feature: ").removeprefix("--")
    name = FLAG_FAMILY.get(name, name)
    return name if name in FEATURES else BY_PATH.get(key)


def work_key(title):
    family = family_of(title)
    return "feature: " + family if family else task_key(title)


def feature_prompt(title, scope):
    paths = []
    for key in scope:
        aliases = sorted(k for k, v in ALIASES.items() if v == key)
        paths.append(" / ".join([key, *aliases]))
    return f"""Investigate and close the compatibility gap behind this request: {title}
Command paths to cover together, with aliases on the same line:
{chr(10).join(paths)}
Inspect every routed use of this feature in Docker and Compose, including existing
support. Implement all applicable missing uses together in the initial commit.
Design the common behavior first, then wire each CLI entry point to it. Include
companion options and preserve command-specific defaults and semantics.
If a spelling has unrelated semantics or is out of scope,
explain the exception. Report implementation and verification per command.
Start with the user workflow. Follow agents/PLAN.md. Inspect the pinned upstream
behavior, current implementation, tests and registration before editing. Check
whether this is already supported, partly supported, or missing in a shared layer.
If the workflow already works with adequate coverage, return ALREADY_SUPPORTED
on the first line with evidence below. Do not manufacture a change.
Trace parsing, defaults, related options,
validation, execution and observable results. Fix the shared cause where appropriate.
Include all equivalent command paths and short flags, their regression coverage
and registration in this same commit. Check sibling commands for shared semantics
and preserve intentional differences. Avoid unrelated expansion or parser-only credit.
Run task compat:check and applicable quality checks. Explain scope and remaining limits.
"""


def session_id(path, tree, offset=None):
    """Match a Codex startup header for this worktree, not a bare ID in the log."""
    if not path.is_file():
        return None
    with path.open("rb") as stream:
        if offset is None:
            # Pre-upgrade jobs have multiple headers in one append-only log.
            stream.seek(max(0, path.stat().st_size - 8 * 1024 * 1024))
            data = stream.read().decode(errors="replace")
        else:
            stream.seek(offset)
            data = stream.read(8192).decode(errors="replace")
    header = (r"(?m)^OpenAI Codex v[^\n]+\n-+\nworkdir: " + re.escape(str(tree)) +
              r"\n(?:[^\n]+\n){1,12}?session id: "
              r"([a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12})\n-+\n")
    ids = re.findall(header, data)
    return ids[-1] if ids else None


def worker_command(job, result):
    cmd = ["codex", "exec", "--sandbox", "workspace-write"]
    session = job.get("session")
    # Codex 0.180.0 inherits the subagent setting on resume and rejects
    # either subagent switch outside a fresh local exec.
    cmd.append("resume" if session else "--no-subagents")
    cmd.extend(["--model", job["model"], "--effort", job["effort"], "-o", str(result)])
    if session:
        cmd.append(session)
    return [*cmd, "-"]


def worker_error(log_path, offset, returncode):
    with log_path.open("rb") as stream:
        stream.seek(offset)
        header = stream.read(4096).decode(errors="replace")
    for line in header.splitlines():
        if line.startswith("OpenAI Codex"):
            break
        if line.startswith("Error: "):
            return f"Codex exited {returncode}. {line[7:][:500]}"
    return f"Codex exited {returncode}. See log."


def worker_result(message):
    subject, _, notes = message.strip().partition("\n")
    unverified = subject.strip() == "REVIEW_UNVERIFIED"
    if unverified:
        subject, _, notes = notes.strip().partition("\n")
        if not subject.strip() or not notes.strip() or subject == "ALREADY_SUPPORTED":
            raise ValueError("Incomplete verification report. Include a subject and outstanding checks.")
    if not subject or subject.startswith("BLOCKED"):
        raise ValueError(message.strip() or "Missing agent response")
    return subject.strip(), notes.strip(), unverified


def git(cwd, *args):
    p = subprocess.run(["git", *args], cwd=cwd, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, errors="replace", timeout=90)
    if p.returncode:
        raise RuntimeError(p.stderr.strip() or p.stdout.strip() or "Git command failed")
    return p.stdout.rstrip("\n")


def check_env():
    env = os.environ.copy()
    # Docker's plugin launcher injects a different socket into config --environment.
    reference = shutil.which("docker-compose")
    if reference:
        env.setdefault("WICK_COMPOSE_REFERENCE", reference)
    return env


def generation_error(path, fallback):
    try:
        with path.open("rb") as log:
            log.seek(max(0, log.seek(0, 2) - 4096))
            lines = log.read().decode(errors="replace").splitlines()
    except OSError:
        return fallback
    if lines and "Failed to run task \"compat:generate\"" in lines[-1]:
        for line in reversed(lines[:-1]):
            if line.startswith("ValueError: Comparison suite changed."):
                return "Compatibility report generation failed. The combined Compose comparison suite needs fresh evidence."
            if line.strip():
                return "Compatibility report generation failed. " + line.strip()[:500]
    return fallback


def staged_resolution(job):
    """Only offer a complete, staged resolution on the expected detached base."""
    tree = Path(job["path"])
    if git(tree, "branch", "--show-current") or git(tree, "rev-parse", "HEAD") != job["base"]:
        raise ValueError("Unexpected resolution worktree HEAD.")
    if git(tree, "ls-files", "--unmerged"):
        raise ValueError("Stage the remaining conflict resolutions first.")
    if git(tree, "diff", "--name-only") or git(tree, "ls-files", "--others", "--exclude-standard"):
        raise ValueError("Review and stage the remaining worktree changes first.")
    git(tree, "diff", "--cached", "--check")
    patch = git(tree, "diff", "--cached", "--stat", "--patch", "--no-ext-diff",
                "--no-textconv", "--full-index", "--no-color")
    if not patch:
        raise ValueError("No staged resolution.")
    return hashlib.sha256(patch.encode()).hexdigest(), patch


def inventory(root, sha):
    readme = git(root, "show", sha + ":README.md")
    scores = {}
    for line in readme.splitlines():
        name = line.split("|")[1].strip() if line.startswith("|") else ""
        if name in ("Docker", "Compose") or name.startswith("Compose YAML"):
            scores[name.split(" ·")[0]] = re.findall(r"\((\d+)/(\d+)\)", line)
    # The generated report separates excluded flags from unsupported flags.
    gaps = []
    prefix = None
    report = git(root, "show", sha + ":agents/COMPAT.md")
    for block in report.split("<summary>"):
        title = block.partition("</summary>")[0]
        if title.endswith("commands and flags"):
            prefix = {"Docker": "docker ", "Compose": "docker compose "}.get(title.split()[0])
        elif prefix and " — " in title and not title.startswith("Global flags"):
            command = title.split(" — ")[0]
            missing = block.partition("**Unsupported**\n\n")[2].partition("\n")[0]
            gaps.extend(prefix + command + " " + f for f in re.findall(r"`(--[\w-]+)`", missing))
    unique = {}
    for gap in [g for g in PRIORITY if g in gaps] + gaps:
        if not excluded(gap):
            unique.setdefault(task_key(gap), gap)
    return scores, list(unique.values())


def clean_main(root):
    if git(root, "branch", "--show-current") != "main" or git(root, "status", "--porcelain"):
        raise ValueError("Switch to main and commit or stash local changes before accepting or checking.")
    return git(root, "rev-parse", "HEAD")


class SourceConflict(Exception):
    pass


class EvidenceRequired(Exception):
    pass


class Queue:
    def __init__(self, root):
        self.root = root
        self.home = root.with_name("." + root.name + "-compat-queue")
        self.home.mkdir(mode=0o700, exist_ok=True)
        self.guard = (self.home / "lock").open("a")
        fcntl.flock(self.guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.lock = threading.RLock()
        self.verifiers = threading.BoundedSemaphore(2)
        self.file = self.home / "queue.json"
        self.jobs = json.loads(self.file.read_text()) if self.file.exists() else {}
        self.limit = 0
        self.accepted = []
        self.resolutions = []
        self.rebase_disabled = self.home / "auto-rebase.disabled"
        self.auto_rebase = not self.rebase_disabled.exists()
        self.closing = False
        self.processes = {}
        self.sha = None
        self.check = dict(state="Unchecked")
        self.check_log = self.home / "main-check.log"
        for job in self.jobs.values():
            job.setdefault("model", CONFIG["model"])
            if job["state"] == "Failed" and "['task', 'compat:generate']" in (job.get("error") or ""):
                job["error"] = generation_error(self.home / (job["id"] + ".log"), job["error"])
            job.setdefault("effort", CONFIG["effort"])
            # Older resolvers left the conflict list in error, blocking refresh_reviews.
            if (job["state"] == "Review" and job.get("conflict") is False
                    and (job.get("error") or "").startswith("Conflicts in ")):
                job["error"] = ""
            if job["state"] in ("Waiting", "Queued") and job.get("conflict"):
                job.update(state="Conflict")
            if job["state"] == "Accepted":
                job.update(state="Review")
            if job["state"] in ("Working", "Merging", "Rebasing", "Verifying"):
                job.update(state="Failed", error="Interrupted. Inspect the worktree before retrying.")
            if job["state"] in ("Failed", "Queued", "Review") and not job.get("session"):
                log = self.home / (job["id"] + ".log")
                job["session"] = session_id(log, job["path"], job.get("log_offset"))
        self.skip_duplicates()
        self.save()

    def claimed(self):
        # A historical single-command commit covers its aliases, not every sibling.
        return {work_key(j["title"]): j["title"] for j in self.jobs.values()
                if j["state"] not in ("Skipped", "Queued", "Merged", "Covered", "Failed")}

    def completed(self):
        return {task_key(j["title"]) for j in self.jobs.values()
                if j["state"] in ("Merged", "Covered")}

    def skip_duplicates(self):
        claimed = self.claimed()
        completed = self.completed()
        for job in self.jobs.values():
            if job["state"] != "Queued":
                continue
            title = job["title"]
            key = work_key(title)
            if excluded(title):
                job.update(state="Skipped", notes="Outside Wick’s compatibility scope.")
            elif key in claimed or (not job.get("retry_from") and task_key(title) in completed):
                job.update(state="Skipped", notes="Already covered by " + claimed.get(key, task_key(title)))
            else:
                claimed[key] = title
                job["scope"] = FEATURES.get(family_of(title), [task_key(title)])

    def save(self):
        tmp = self.file.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.jobs))
        tmp.replace(self.file)

    def snapshot(self, selected):
        with self.lock:
            sha = git(self.root, "rev-parse", "refs/heads/main")
            if sha != self.sha:
                self.scores, self.gaps = inventory(self.root, sha)
                self.sha = sha
            # Manual staging can happen while the server is running. Project it
            # into the review list without committing anything on a page read.
            jobs = []
            staged_diff = None
            for j in self.jobs.values():
                if j.get("conflict") and j["state"] in ("Failed", "Conflict"):
                    try:
                        token, patch = staged_resolution(j)
                    except (ValueError, RuntimeError, OSError, subprocess.TimeoutExpired):
                        pass
                    else:
                        j = dict(j, state="Review", conflict=False, resolution=token)
                        if j["id"] == selected:
                            staged_diff = patch
                jobs.append(j)
            used = {work_key(j["title"]) for j in jobs if j["state"] not in ("Merged", "Skipped", "Covered")}
            completed = self.completed()
            groups = {}
            for gap in self.gaps:
                key = work_key(gap)
                if key not in used and task_key(gap) not in completed and key not in completed:
                    groups.setdefault(key, []).append(gap)
            data = dict(main=sha, scores=self.scores, aliases=ALIASES, families=BY_PATH,
                        groups=groups, gaps=list(groups),
                        limit=self.limit, resolver=True, cancelQueued=True, config=CONFIG, jobs=jobs)
            data["autoRebase"] = self.auto_rebase
            data["verifyWorktree"] = True
            data["flagFamilies"] = FLAG_FAMILY
            data["check"] = self.check.copy()
            if self.check.get("sha"):
                if self.check["sha"] != sha and self.check["state"] != "Running":
                    data["check"]["state"] = "Stale"
                if self.check_log.exists():
                    with self.check_log.open("rb") as f:
                        f.seek(max(0, f.seek(0, os.SEEK_END) - 24000))
                        data["check"]["log"] = f.read().decode(errors="replace")
            if selected in self.jobs:
                job = self.jobs[selected]
                log = self.home / (selected + ".log")
                if log.exists():
                    with log.open("rb") as f:
                        f.seek(max(0, log.stat().st_size - 24000))
                        data["log"] = f.read().decode(errors="replace")
                if staged_diff is not None:
                    data["diff"] = staged_diff
                elif job["state"] in ("Review", "Merged", "Conflict") and job.get("commit"):
                    data["diff"] = git(self.root, "show", "--format=", "--stat", "--patch",
                                       "--no-ext-diff", "--no-color", job["commit"])
            return json.dumps(data).encode()

    def action(self, req):
        with self.lock:
            action = req["action"]
            if action == "check":
                if self.check["state"] == "Running" or self.accepted or any(
                        j["state"] == "Merging" for j in self.jobs.values()):
                    raise ValueError("Wait for the current check or merges to finish.")
                sha = clean_main(self.root)
                self.check_log.write_bytes(b"")
                self.check = dict(state="Running", sha=sha)
                threading.Thread(target=self.check_main, args=(sha,)).start()
                return
            if action == "autoRebase":
                enabled = req["enabled"] is True
                if enabled:
                    self.rebase_disabled.unlink(missing_ok=True)
                else:
                    self.rebase_disabled.touch()
                self.auto_rebase = enabled
            elif action == "cancelQueued":
                for key in req["ids"]:
                    job = self.jobs.get(key)
                    if job and job["state"] == "Queued":
                        job["state"] = job.pop("retry_from", "Skipped")
            elif action == "start":
                titles = list(dict.fromkeys(t.strip() for t in req["batch"].splitlines() if t.strip()))
                limit = req["limit"]
                if type(limit) != int or not 0 <= limit <= 8 or len(titles) > 40 or any(len(t) > 500 for t in titles):
                    raise ValueError("Use 0–8 agents and up to 40 tasks of 500 characters each.")
                model = req.get("model", CONFIG["model"])
                effort = req.get("effort", CONFIG["effort"])
                if model not in CONFIG["models"] or effort not in CONFIG["efforts"]:
                    raise ValueError("Choose a configured model and effort.")
                self.limit = limit
                used = {work_key(j["title"]) for j in self.jobs.values()
                        if j["state"] not in ("Merged", "Skipped", "Covered")}
                completed = self.completed()
                for title in titles:
                    if excluded(title):
                        continue
                    if work_key(title) in used or task_key(title) in completed or work_key(title) in completed:
                        continue
                    used.add(work_key(title))
                    key = secrets.token_hex(6)
                    self.jobs[key] = dict(id=key, title=title, state="Queued", path=str(self.home / key),
                                          model=model, effort=effort)
            else:
                job = self.jobs[req["id"]]
                state = job["state"]
                if action == "verify" and req.get("commit") == job.get("commit") and job.get("commit"):
                    repair = (state == "Failed" and job.get("conflict") and
                              "suite needs fresh evidence" in job.get("error", ""))
                    if state != "Review" and not repair:
                        raise ValueError("Refresh before verifying this job.")
                    job.update(state="Verifying", error="")
                    self.save()
                    threading.Thread(target=self.verify_worktree, args=(job, repair)).start()
                    return
                if action == "resolved" and state in ("Failed", "Conflict") and job.get("conflict"):
                    token, _ = staged_resolution(job)
                    if token != req["resolution"]:
                        raise ValueError("The staged resolution changed. Review the new diff.")
                    tree = Path(job["path"])
                    git(tree, "commit", "-m", job["subject"])
                    job.update(state="Review", conflict=False, error="",
                               commit=git(tree, "rev-parse", "HEAD"),
                               notes="Manually resolved. No additional checks ran.\n\n" + job.get("notes", ""))
                    self.schedule()
                    return
                elif action == "accept" and state == "Review" and req["commit"] == job["commit"]:
                    clean_main(self.root)
                    job.update(state="Accepted", error="")
                    self.accepted.append(job)
                elif action == "withdraw" and state == "Accepted":
                    self.accepted.remove(job)
                    job.update(state="Review")
                elif action == "retry" and state in ("Failed", "Conflict", "Review"):
                    if not job.get("conflict") and any(
                            other is not job and other["state"] in ("Queued", "Working", "Review", "Accepted",
                                                                     "Rebasing", "Merging", "Waiting", "Verifying")
                            and work_key(other["title"]) == work_key(job["title"])
                            for other in self.jobs.values()):
                        raise ValueError("Another job already covers this feature.")
                    if req.get("fresh") is True:
                        job["session"] = None
                    job.update(feedback=req.get("feedback", "")[:2000], error="")
                    if job.get("conflict"):
                        job.update(state="Waiting")
                        self.resolutions.append(job)
                    else:
                        job.update(state="Queued", retry_from=state)
                elif action == "withdraw" and state == "Waiting":
                    self.resolutions.remove(job)
                    job.update(state="Conflict")
                elif action == "skip" and state in ("Queued", "Failed", "Conflict", "Review"):
                    job.update(state="Skipped")
                elif action == "stop" and state == "Working":
                    self.stop(job)
                else:
                    raise ValueError("Job changed. Refresh before trying again.")
            self.schedule()

    def check_main(self, sha):
        try:
            with self.check_log.open("ab") as log:
                subprocess.run(["task", "compat:check"], cwd=self.root, stdout=log,
                               stderr=log, check=True, env=check_env())
            if clean_main(self.root) != sha:
                raise ValueError("Main changed during the check.")
            result = dict(state="Passed", sha=sha)
        except Exception as e:
            result = dict(state="Failed", sha=sha, error=str(e))
        with self.lock:
            self.check = result
            self.schedule()

    def stop(self, job):
        job["cancelled"] = True
        p = self.processes.get(job["id"])
        if p and p.poll() is None:
            os.killpg(p.pid, signal.SIGTERM)

    def refresh_reviews(self):
        """Coalesce a burst of approvals before refreshing unapproved work."""
        with self.lock:
            if not self.auto_rebase or self.closing or self.accepted:
                return
            jobs = self.jobs.values()
            if any(j["state"] == "Merging" for j in jobs):
                return
            slots = 3 - sum(j["state"] == "Rebasing" for j in jobs)
            pending = [j for j in jobs if j["state"] == "Review" and j.get("commit")
                       and j.get("base") and not j.get("error")]
            if slots <= 0 or not pending:
                return
            base = git(self.root, "rev-parse", "refs/heads/main")
            stale = [j for j in pending if j["base"] != base][:slots]
            for job in stale:
                job.update(state="Rebasing", target=base, phase="Checking worktree")
            if stale:
                self.save()
                for job in stale:
                    threading.Thread(target=self.rebase, args=(job, base)).start()

    def schedule(self):
        self.skip_duplicates()
        if self.accepted and self.check["state"] != "Running" and not any(j["state"] == "Merging" for j in self.jobs.values()):
            job = self.accepted.pop(0)
            job.update(state="Merging")
            threading.Thread(target=self.merge, args=(job,)).start()
        workers = [j for j in self.jobs.values() if j["state"] == "Working"]
        # One dedicated resolver plus idle feature slots, never more than limit+1.
        resolving = any(j.get("conflict") for j in workers)
        slots = max(0, self.limit - len(workers) + int(resolving))
        capacity = slots + int(not resolving)
        while self.resolutions and capacity:
            job = self.resolutions.pop(0)
            job.update(state="Working", cancelled=False)
            threading.Thread(target=self.work, args=(job,)).start()
            capacity -= 1
        slots = min(slots, capacity)
        for job in self.jobs.values():
            if slots > 0 and job["state"] == "Queued":
                job.update(state="Working", cancelled=False)
                threading.Thread(target=self.work, args=(job,)).start()
                slots -= 1
        self.save()
        self.refresh_reviews()

    def finish(self, job, state, **fields):
        with self.lock:
            job.pop("phase", None)
            job.update(state=state, **fields)
            self.schedule()

    def work(self, job):
        key, tree = job["id"], Path(job["path"])
        try:
            if not tree.exists():
                base = git(self.root, "rev-parse", "refs/heads/main")
                git(self.root, "worktree", "add", "--detach", str(tree), base)
                with self.lock:
                    job.update(base=base)
                    self.save()
                if (self.root / "zig-pkg").is_dir():
                    shutil.copytree(self.root / "zig-pkg", tree / "zig-pkg", dirs_exist_ok=True)
            head = git(tree, "rev-parse", "HEAD")
            if head not in (job["base"], job.get("commit")):
                raise ValueError("Unexpected worktree HEAD. Inspect it manually.")
            if job.get("conflict"):
                prompt = f"""Resolve the current cherry-pick conflicts for {job['title']}
HEAD is main. Keep both features. Inspect the unmerged paths and staged changes.
For pre-migration patches, move flag additions from handlers.py and parser.zig
into the corresponding registrations JSON (flags and allow_false) if present.
Resolve only the conflicting changes. Do not run Zig, tests, kernel builds or
provisioning. The queue regenerates tables and reports. Missing runtime tests
are not a blocker. Report the resolution and any outstanding verification.
"""
            else:
                prompt = feature_prompt(job["title"], job.get("scope", [task_key(job["title"])]))
            prompt += f"""Follow AGENTS.md. Stay in this worktree. Do not commit, switch branches,
merge, push, or edit Git metadata. The queue stages and commits your files.
Use disposable engines only. Shared read-only kernels: {self.root}/zig-out/share/wick.
Report checks and untested paths separately. Begin your final response with one plain
conventional commit subject line, followed by a newline and your review notes.
Do not build kernels or provision missing dependencies. If implementation is incomplete,
checks fail because of your changes, or you are unsure of the cause, begin with BLOCKED.
"""
            if job.get("conflict"):
                prompt += """Do not use REVIEW_UNVERIFIED for deliberately skipped checks.
Do not edit suite checksums by hand. The queue runs offline verification separately.
"""
            else:
                prompt += """If required verification is blocked by unavailable infrastructure,
put REVIEW_UNVERIFIED alone on line one, then the subject, checks and outstanding risks.
Report confirmed baseline failures separately. They do not invalidate passed feature checks.
"""
            if job.get("session"):
                prompt += """Continue this job in the existing worktree. Inspect its current diff and
HEAD first, since it may have been rebased. Preserve prior work and use the instructions
in this turn for scope and reporting. Do not repeat completed work unnecessarily.
"""
            prompt += "Reviewer feedback: " + job.get("feedback", "")
            result = self.home / (key + ".txt")
            result.write_text("")
            log_path = self.home / (key + ".log")
            with log_path.open("ab") as log:
                with self.lock:
                    if job["cancelled"]:
                        raise ValueError("Stopped")
                    session = job.get("session")
                    log.write(b"\n")
                    log.flush()
                    job.update(log_offset=log.tell(), resumed=bool(session))
                    self.save()
                    p = subprocess.Popen(worker_command(job, result),
                                         cwd=tree, stdin=subprocess.PIPE, stdout=log, stderr=log,
                                         env=dict(check_env(), ZIG_GLOBAL_CACHE_DIR=str(tree / ".zig-cache/global")),
                                         start_new_session=True)
                    self.processes[key] = p
                try:
                    p.communicate(prompt.encode(), timeout=5400)
                except subprocess.TimeoutExpired:
                    os.killpg(p.pid, signal.SIGKILL)
                    p.wait()
                    raise ValueError("Agent timed out after 90 minutes. Worktree preserved.")
                finally:
                    with self.lock:
                        self.processes.pop(key, None)
                        if not session:
                            job["session"] = session_id(log_path, tree, job["log_offset"])
                        self.save()
            if job["cancelled"]:
                raise ValueError("Stopped")
            if p.returncode:
                raise ValueError(worker_error(log_path, job["log_offset"], p.returncode))
            subject, notes, unverified = worker_result(result.read_text())
            if git(tree, "rev-parse", "HEAD") != head or git(tree, "branch", "--show-current"):
                raise ValueError("Agent changed Git HEAD.")
            if subject == "ALREADY_SUPPORTED" and not job.get("commit"):
                if git(tree, "status", "--porcelain") or not notes.strip():
                    raise ValueError("Already supported requires a clean tree and evidence.")
                git(self.root, "worktree", "remove", str(tree))
                self.finish(job, "Covered", notes=notes.strip())
                return
            if job.get("conflict") and job.get("notes"):
                original = job["notes"].split("\n\nLatest conflict resolution\n", 1)[0]
                notes = original + "\n\nLatest conflict resolution\n" + notes
            if job.get("conflict") or unverified:
                with self.lock:
                    job.update(state="Verifying", subject=subject, notes=notes.strip(),
                               unverified=unverified or job.get("unverified", False))
                    self.schedule()
                self.verify_worktree(job, bool(job.get("conflict")), worker_head=head)
                return
            git(tree, "add", "-A")
            git(tree, "diff", "--cached", "--check", job["base"])
            if not git(tree, "diff", "--cached", "--name-only", job["base"]):
                raise ValueError("No changes. " + notes)
            args = ["--amend"] if head != job["base"] else []
            git(tree, "commit", *args, "-m", subject)
            self.finish(job, "Review", error="", commit=git(tree, "rev-parse", "HEAD"),
                        subject=subject, notes=notes.strip(), conflict=False,
                        unverified=False, offline=None)
        except Exception as e:
            self.finish(job, "Failed", error=str(e))

    def verify_worktree(self, job, repair, worker_head=None):
        with self.verifiers:
            self._verify_worktree(job, repair, worker_head)

    def _verify_worktree(self, job, repair, worker_head):
        tree = Path(job["path"])
        head = worker_head or (job["base"] if repair else job["commit"])
        try:
            if git(tree, "branch", "--show-current") or git(tree, "rev-parse", "HEAD") != head:
                raise ValueError("Worktree HEAD changed before verification.")
            if not worker_head and not repair and git(tree, "status", "--porcelain"):
                raise ValueError("Worktree changed after review.")
            git(tree, "diff", "--check", job["base"])
            with (self.home / (job["id"] + ".log")).open("ab") as log:
                def run(*cmd):
                    log.write(("\n$ " + " ".join(cmd) + "\n").encode())
                    log.flush()
                    subprocess.run(cmd, cwd=tree, stdout=log, stderr=log, env=check_env(),
                                   check=True, timeout=1200)

                paths = git(tree, "diff", "--name-only", "--diff-filter=ACMR",
                            job["base"], "--", "*.zig").splitlines()
                if paths:
                    run("zig", "fmt", *paths)
                if repair:
                    suite = "src/wick/compose/compare.py"
                    if git(tree, "diff", "--name-only", job["base"], "--", suite):
                        run(sys.executable, "-B", "src/wick/compat/generate.py")
                        run("zig", "build", "wick-client")
                        run(sys.executable, "-B", "src/wick/compat/verify.py", "zig-out/bin/wick", "--record")
                    self.regenerate(tree, log)
                run("zig", "build", "check")
                run("task", "compat:check")
            if git(tree, "branch", "--show-current") or git(tree, "rev-parse", "HEAD") != head:
                raise ValueError("Worktree HEAD changed during verification.")
            if worker_head or repair:
                git(tree, "add", "-A" if worker_head else "-u")
            elif paths:
                git(tree, "add", "--", *paths)
            git(tree, "diff", "--cached", "--check", job["base"])
            if not git(tree, "diff", "--cached", "--name-only", job["base"]):
                raise ValueError("No feature changes remain.")
            if git(tree, "diff", "--name-only") or git(tree, "ls-files", "--others", "--exclude-standard"):
                raise ValueError("Unexpected changes remain after verification.")
            if git(tree, "diff", "--cached", "--name-only"):
                args = ["--amend"] if head != job["base"] else []
                git(tree, "commit", *args, "-m", job["subject"])
            commit = git(tree, "rev-parse", "HEAD")
            self.finish(job, "Review", commit=commit, offline=commit, conflict=False, error="")
        except Exception as e:
            self.finish(job, "Failed", error=f"Worktree verification failed. {e} See log.")

    def regenerate(self, tree, log):
        try:
            subprocess.run(["task", "compat:generate"], cwd=tree, stdout=log, stderr=log, check=True)
        except subprocess.CalledProcessError as exc:
            raise RuntimeError(generation_error(Path(log.name), str(exc))) from exc

    def phase(self, job, base, message):
        with self.lock:
            job.update(target=base, phase=message)

    def replay(self, job, tree, base, log):
        previous = job["commit"]
        if (git(tree, "branch", "--show-current") or git(tree, "rev-parse", "HEAD") != previous
                or git(tree, "rev-parse", "HEAD^") != job["base"] or git(tree, "status", "--porcelain")):
            raise ValueError("Worktree changed. Inspect it before rebasing.")
        self.phase(job, base, "Applying feature commit")
        git(tree, "switch", "--detach", base)
        with self.lock:
            job.update(base=base)
            self.save()
        conflicts = set()
        try:
            git(tree, "cherry-pick", "--no-commit", previous)
        except RuntimeError:
            conflicts = set(git(tree, "diff", "--name-only", "--diff-filter=U").splitlines())
            if not conflicts:
                git(tree, "switch", "--detach", previous)
                with self.lock:
                    job.update(base=git(tree, "rev-parse", "HEAD^"), conflict=False)
                raise
        if "README.md" in conflicts:
            # Discard only the generated score block, never prose changes.
            def prose(ref):
                return re.sub(r"<!-- wick-compat:start -->.*?<!-- wick-compat:end -->", "",
                              git(tree, "show", ref + ":README.md"), flags=re.S)
            if prose(previous) == prose(previous + "^"):
                git(tree, "restore", "--source=HEAD", "--staged", "--worktree", "--", "README.md")
                conflicts.remove("README.md")
        generated = conflicts & GENERATED
        if generated:
            git(tree, "restore", "--source=HEAD", "--staged", "--worktree", "--", *sorted(generated))
        if conflicts - generated:
            raise SourceConflict("Conflicts in " + ", ".join(sorted(conflicts - generated)))
        self.phase(job, base, "Refreshing compatibility tables")
        try:
            self.regenerate(tree, log)
        except RuntimeError as error:
            if "suite needs fresh evidence" not in str(error):
                raise
            # The replay is still on the detached base. Return to review after
            # recording fresh evidence, even if this started as an approval.
            raise EvidenceRequired(str(error)) from error
        self.phase(job, base, "Saving rebased commit")
        git(tree, "add", "-u")
        git(tree, "diff", "--cached", "--check")
        git(tree, "commit", "-C", previous)
        with self.lock:
            job.update(commit=git(tree, "rev-parse", "HEAD"), conflict=False)
            self.save()

    def source_conflict(self, job, error):
        with self.lock:
            job.update(conflict=True)
            if self.auto_rebase and not self.closing:
                self.resolutions.append(job)
                self.finish(job, "Waiting", error=str(error))
            else:
                self.finish(job, "Conflict", error=str(error))

    def refresh_evidence(self, job):
        self.finish(job, "Verifying", conflict=True, error="")
        self.verify_worktree(job, True)

    def rebase(self, job, base):
        try:
            with (self.home / (job["id"] + ".log")).open("ab") as log:
                self.replay(job, Path(job["path"]), base, log)
        except EvidenceRequired:
            self.refresh_evidence(job)
        except SourceConflict as e:
            self.source_conflict(job, e)
        except Exception as e:
            self.finish(job, "Failed", error=str(e))
        else:
            if job.get("offline") or job.get("unverified"):
                self.finish(job, "Verifying", error="")
                self.verify_worktree(job, False)
            else:
                self.finish(job, "Review", error="")

    def merge(self, job):
        tree = Path(job["path"])
        try:
            base = clean_main(self.root)
            if git(tree, "rev-parse", "HEAD") != job["commit"] or git(tree, "status", "--porcelain"):
                raise ValueError("Worktree changed after review.")
            if job["base"] != base:
                with (self.home / (job["id"] + ".log")).open("ab") as log:
                    self.replay(job, tree, base, log)
            if clean_main(self.root) != base or git(tree, "rev-parse", "HEAD^") != base:
                raise ValueError("Main changed during merge. Accept again to retry.")
            if git(tree, "rev-parse", "HEAD") != job["commit"] or git(tree, "status", "--porcelain"):
                raise ValueError("Worktree changed during merge.")
            git(self.root, "merge", "--ff-only", job["commit"])
        except EvidenceRequired:
            self.refresh_evidence(job)
            return
        except SourceConflict as e:
            self.source_conflict(job, e)
            return
        except Exception as e:
            self.finish(job, "Conflict" if job.get("conflict") else "Review", error=str(e))
            return
        try:
            git(self.root, "worktree", "remove", str(tree))
            self.finish(job, "Merged")
        except Exception as e:
            self.finish(job, "Merged", error="Worktree cleanup failed. " + str(e))


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, data, mime="application/json", code=200):
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", "default-src 'self'; frame-ancestors 'none'; base-uri 'none'")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.headers.get("Host") != self.server.local:
            return self.send_error(403)
        path, _, key = self.path.partition("?")
        assets = {"/": (HERE / "index.html", "text/html; charset=utf-8"),
                  "/app.js": (HERE / "app.js", "text/javascript"),
                  "/app.css": (HERE / "app.css", "text/css"),
                  "/candle.svg": (ROOT / "site/candle.svg", "image/svg+xml"),
                  "/font": (ROOT / "site/bricolage-grotesque.woff2", "font/woff2")}
        if path == "/state":
            self.reply(self.server.queue.snapshot(key))
        elif path in assets:
            file, mime = assets[path]
            self.reply(file.read_bytes(), mime)
        else:
            self.send_error(404)

    def do_POST(self):
        host = self.server.local
        if (self.path != "/action" or self.headers.get("Host") != host or
                self.headers.get("Origin") != "http://" + host or
                self.headers.get("Content-Type") != "application/json"):
            return self.send_error(403)
        try:
            length = int(self.headers["Content-Length"])
            if not 0 < length <= 65536:
                raise ValueError("Invalid request length")
            self.server.queue.action(json.loads(self.rfile.read(length)))
            self.reply(b"{}")
        except Exception as e:
            self.reply(json.dumps({"error": str(e)}).encode(), code=400)


class QueueServer(http.server.ThreadingHTTPServer):
    next_refresh = 0

    def service_actions(self):
        # Also notice main advancing outside the dashboard, even with no tab open.
        now = time.monotonic()
        if now < self.next_refresh:
            return
        self.next_refresh = now + 1
        try:
            self.queue.refresh_reviews()
        except (RuntimeError, OSError, subprocess.TimeoutExpired) as e:
            print(f"Could not refresh reviews: {e}", file=sys.stderr)


def serve(root, port):
    queue = Queue(root)
    with QueueServer(("127.0.0.1", port), Handler) as server:
        server.queue = queue
        server.local = f"127.0.0.1:{server.server_port}"
        print("http://" + server.local, flush=True)
        try:
            server.serve_forever(poll_interval=2)
        except KeyboardInterrupt:
            with queue.lock:
                queue.closing = True
                queue.limit = 0
                for job in queue.accepted:
                    job.update(state="Review")
                queue.accepted.clear()
                for job in queue.resolutions:
                    job.update(state="Conflict")
                queue.resolutions.clear()
                queue.save()
                for job in queue.jobs.values():
                    if job["state"] == "Working":
                        queue.stop(job)


if __name__ == "__main__":
    serve(ROOT, int(sys.argv[1]) if len(sys.argv) > 1 else 8092)
