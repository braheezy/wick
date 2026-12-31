# Local compatibility queue

Run `task compat:queue` from the main checkout and open
[127.0.0.1:8092](http://127.0.0.1:8092). Override the port with
`task compat:queue PORT=8093`. Use Python 3.9+, a signed-in Codex CLI,
a configured Git identity, and the usual Wick build tools. Run
`task compat:check` once to warm the local Zig dependencies.

The batch form defaults to `gpt-6.2-sol` with `medium` effort. Change either
for a batch or edit [config.json](config.json) and restart for new defaults.
Each job keeps its selections through retries, revisions and conflict resolution,
independent of the global Codex configuration.

Retries, revisions and conflict handling resume the job's Codex conversation
by ID in the same worktree. The queue recovers older IDs from matching
worktree headers in local logs. Without a known ID, the next attempt starts
a fresh conversation. If Codex cannot resume a recorded session, use
**New conversation** to keep the files and start with fresh context.
The time limit remains 90 minutes per attempt.

**Verify pending** checks previously unverified reviews and failed Compose
evidence updates. **Verify worktree** checks one job. New conflict resolutions
and workers reporting `REVIEW_UNVERIFIED` enter **Verifying** automatically.
Two checks can run concurrently outside the agent slots. The queue formats
changed Zig files, runs `zig build check` and `task compat:check`, and saves
the result on the detached feature commit. When resolution changes the Compose
suite, the queue builds the client and records new evidence after parity passes.
It prefers standalone docker-compose unless WICK_COMPOSE_REFERENCE is set.

**Review · offline passed** applies only to that commit. Check agent notes
for runtime limitations and quality warnings. Verification never builds kernels
or merges into main. Failed checks leave the worktree available for correction.

1. Edit the suggested batch. Each feature gets one agent and one commit.
   The preview lists gaps on local main. The agent also sees related command
   paths that already have support so it can preserve their behavior.
   For example, `feature: attach`, `docker run -a`, and `docker compose up --attach`
   select the same assignment. Enter a specific reproducer as plain text
   to investigate a separate bug.
2. Choose 1–8 parallel agents and start the batch. Each worker gets a detached
   worktree at the main commit current when it starts. The queue copies an
   existing zig-pkg directory and points the agent at the main checkout's
   kernel directory. Codex runs in workspace-write mode. Network, hardware
   or cache restrictions can leave checks unverified. Read the agent notes.
   A worker that confirms existing coverage without changing files can report
   `ALREADY_SUPPORTED` with evidence. These jobs appear as Covered in history.
3. Review the subject, diff and test results. Request changes in the same
   worktree or accept the commit. Approvals run in click order. You can
   withdraw a waiting approval. Leave main clean and checked out while merging.
4. **Auto-rebase** turns on with the first batch or resume. Toggle it directly
   to refresh pending reviews while feature starts remain paused. The setting
   resets on server restart. Up to three idle reviews at a time replay their
   single commit onto local main in separate worktrees. The queue refreshes
   generated tables and reports. Source conflicts go to agents automatically.
   The sidebar shows the current step and target commit. A completed rebase
   shows the new base even when it finished between polls.
   Acceptances run first, in order. A clean replay during acceptance retains
   approval. An agent resolution always needs another review. Nothing is pushed.
5. Click **Check main** after merging to run `task compat:check` on the clean
   checkout. Expand the status for output. New approvals wait until the check
   finishes, even if it fails. Results become stale when main moves and reset
   on server restart.

Use this only on a trusted, single-user machine. The loopback server checks
the browser origin but has no login. Local processes can control it. Jobs
use local Codex credentials and Git configuration. Git hooks and accepted
build scripts run on the host. Don't put secrets in tasks or logs.

The queue groups matching flag names across routed commands. It reads redirects
from Wick's handler registry and command aliases and short options from the
pinned snapshots. [features.json](features.json) groups related options with
different names. The attestations family includes provenance, SBOM, generic
attestations and build push/export handling across Compose and Buildx.
Standalone image push remains separate. Workers must inspect shared behavior, cover all applicable
paths and explain exceptions. Restart after changing the mappings.
Startup and dispatch skip duplicate pending assignments. Existing worktrees
and review history remain available.

One dedicated conflict agent runs outside the feature limit. Waiting
resolutions also use free feature slots before new features start. When
auto-rebase is off, **Handle merge conflict** queues a resolution manually.
Turning it off prevents new automatic requests. Work already dispatched
continues. Cancel a waiting resolution individually. Restarting returns
waiting requests to Conflict.

**Pause queue** prevents new feature starts. **Cancel queued** moves waiting tasks to
skipped history and restores pending revisions to their prior state. Active workers and approved merges
continue. Closing the tab leaves the server running. Ctrl-C stops agents,
cancels waiting approvals and lets a merge in progress finish. Restarting
leaves the queue paused. Inspect interrupted work before retrying.

State, recent agent responses, logs and worktrees live in a private sibling
directory named `.wick-compat-queue` for a checkout named `wick`. Successful
merges remove their worktrees. Skip retains files for manual inspection.
After checking a skipped tree, use `git worktree remove <path>` to reclaim
disk space. Logs remain in the sibling directory.

Run `python3 -B agents/queue/test.py` for disposable Git integration tests.
They use stand-ins for Codex and Task and never touch the real branch.
