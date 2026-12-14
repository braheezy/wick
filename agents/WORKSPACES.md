# Guest-native workspace experiment

Keep Docker bind mounts live on VirtioFS. Offer a separate synchronized
workspace only after testing larger trees, arbitrary editors and recovery.
This experiment gives Linux an ordinary directory in the container's
tmpfs-backed OverlayFS upper. The guest reads files locally. The host
checks for changes at explicit command boundaries. No production Docker
API, VMM device or mount semantics changed.

## Reproduce

Prepare the ARM64 tools from [the Git and TinyCC probe](PROJECTS.md#git-status-and-incremental-c-builds).
Use an empty stage and a host descriptor limit above 600. The test
creates a disposable project and downloads Alpine. Only the tool
directory is supplied by the caller.

```sh
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel/Image --workspace "$work/tools"
```

## Method

The [Python coordinator](../wick/workspace_test.py) watches each tracked
file and directory using macOS kqueue. It rereads changed files, compares
bytes with the last acknowledged state, and enumerates affected directories
after structural changes. A full event buffer or lost watch state triggers
a new scan. The probe handles fixed subdirectories, regular files up to
16 KiB and batches up to 512 records and 512 KiB. It retains base bytes
in memory. The Git object database and refs are seeded once. Only the
fixture's worktree files and Git index participate in subsequent updates.

One atomic file replacement on the read-only project export publishes
a batch from the host. A separate SHA-256 digest travels with the command.
Workspace fixture v1 begins with `WM01` followed by sorted records. Each
record has a path length (u8), prior presence (u8), payload length (u32
little endian, all ones for deletion), prior SHA-256 (32 bytes), relative
path and payload. Missing and empty files are distinct.

The [Zig guest helper](../wick/workspace_probe.zig) verifies the digest,
rejects traversal and duplicates, and checks all target contents against
their base or intended result before writing. The coordinator excludes
other writers and readers until completion. A single reserved scratch
file and rename publish each replacement. A failure can leave some
files committed. Replay the same pending batch before accepting new
changes. An acknowledgement loss followed by a later host edit exercises
this ordering. No cross-file atomicity or durable crash journal is claimed.

## Results

M3 Pro, one vCPU, 256 MiB, Linux 6.12.121-wisp, Docker CLI 29.10.2,
same Alpine digest as the [paired comparison](BENCHMARKS.md). One
container, milliseconds, median / p95 including CLI exec. The first
two rows use 30 timed rounds after three warmups. Git 2.43 and TinyCC
0.9.27 use 20 rounds after one warmup.

| Operation | Live bind | Replica | Guest-local control |
| --- | ---: | ---: | ---: |
| Stat 256 files | 23.93 / 24.85 | 14.13 / 14.87 | 14.28 / 14.67 |
| Hash 256 × 1 KiB | 33.75 / 34.40 | 15.75 / 16.50 | 15.69 / 16.08 |
| Clean Git status | 44.71 / 45.85 | 14.32 / 15.09 | 14.54 / 15.17 |
| Dirty Git status | 45.76 / 47.24 | 14.54 / 15.08 | 14.72 / 15.21 |
| One changed C unit | 18.72 / 19.70 | 17.84 / 18.25 | 17.26 / 17.78 |

The read workloads include a no-change barrier. The staged rename, edit,
creation, deletion and index update took a separate 2.44 ms (10,029 bytes)
before repeated dirty status. The build includes discovery, publishing
the delta and running the helper inside the build command. Each result
matched native Git or the fresh guest build. A separate apply exec in an
earlier build trial cost enough to erase the small incremental win.

Each 1 KiB edit transferred 1,076 bytes. From the first explicit check
immediately after saving through Engine API exit inspection, 30 in-place
edits measured 1.42 / 1.52 ms and 30 atomic replacements 1.82 / 2.00 ms.
Both restored mtime. The following 60 unchanged checks took 0.032 / 0.037 ms.
These exclude the later independent content check and time waiting for
the next command. They meet the 5 ms tail target and miss the 1 ms median
target. A running process has no automatic visibility guarantee.

The first 385-file barrier transferred 306,652 bytes in 21.83 ms including
13.11 ms of host preparation. Tool installation, directory setup and
seeding Git metadata are separate. An earlier trial using a fresh random
temporary name per file spent 640 ms in the guest commit loop. Reusing
a reserved name brought that phase to 1.38 ms in a diagnostic trial.
A forced history gap took 15.41 ms to rescan and republish one changed
file. Clearing the coordinator's entire in-memory state and rediscovering
an already matching tree cost 18.22 ms and transferred the full batch.

## Decision and limits

The two endpoints have a single coordinator. Comparing base, host and
guest bytes suffices for the tested conflicts. The fixed writeback exercise
imports a guest create, edit and deletion through explicit reads and
preserves both sides on edit/edit and edit/delete conflicts. It uses one
known path and serialized writers. There is no general reverse watcher,
automatic merge, persistent recovery or safe concurrent writeback here.
Do not enable writeback on a real project based on this experiment.

Next measure discovery on larger trees with a bounded descriptor budget.
Use the [existing detector experiments](NOTES.md#73-filesystem-sharing)
to compare directory watches with batched metadata reads and missed-event
recovery. Measure persistent ext4 staging, command-to-command idle CPU,
concurrent writers and background visibility. Compare delta transport
against the existing shared-memory channel once timings isolate transport
cost. Retain the live bind control and compare equivalent visibility
guarantees before claiming parity with Kiri or Colima.
