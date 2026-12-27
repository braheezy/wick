# Guest-native workspaces

## Snapshot change discovery

Use `snapshot-base=N project-discover=/absolute/path` for an explicit
read-only publication boundary without a writer-supplied list. Start
at zero with a fresh private store. Supply only the last successful
generation on later boots. The harness rejects change records in this
mode. Pause writers while preparing the tree. Edits after capture
become eligible at the next boot. Running containers keep the same
immutable view. No watcher runs between boots.

[Discovery](../src/wick/host/Snapshot.zig) claims the private generation
and sorts each directory's previous entries by exact name bytes.
Match each source name and kind exactly once to catch case changes,
deletions and directory changes even on a case-insensitive volume.
Any layout mismatch discards partial work and repeats capture with
a fresh source cursor. A failed scan cannot publish a generation.

For regular files through 64 KiB, compare mode, size, mtime and every
byte before reuse. Larger files always get a fresh APFS clone. The
threshold is an experimental bound on comparison work. Inode and
ctime belong to the clone. Directory metadata remains synthetic.
The walk retains the capture bounds of 4096 entries and depth 16.
Scratch storage includes at most 4 MiB of component buffers and two
64 KiB read buffers, released before guest startup. The scan inspects
every entry even on unchanged trees. See [measurements](BENCHMARKS.md#snapshot-change-discovery).

## Managed snapshot batches

The [snapshot experiment](NOTES.md#read-only-project-snapshots)
retains host APFS clones across serial VM sessions. A cooperating
supervisor supplies a complete batch to [Wick](../src/wick/workspace/Workspace.zig)
before the VM boots. This path shares neither the guest replica manifest
nor the watcher queue. The ext4 and tmpfs workflows below are unchanged.

For example, after generation 1 exits cleanly, pass these arguments
between the volume and store options in the parity smoke harness.

```sh
snapshot-base=1 snapshot-count=2 replace=src/a replace=src/b "project-publish=$source_dir"
```

The count is the writer's expected number of distinct records before
delivery. Use `snapshot-count=0` only for a known unchanged tree.
Omit the count if the writer cannot reconstruct history. Report layout
changes with `snapshot-count=1 tree-changed`. Missing counts, count
mismatches, duplicates, more than 256 records and explicit layout
changes all select full capture. A count cannot detect substitution
of a different path or an edit absent from the writer's own records.

The host must claim the exact previous generation even when rebuilding.
If a replacement discovers an added, deleted or retyped path, abandon
all partial edits and rebuild from the pinned source. Cleanup and capture
run before the guest starts. Unsafe sources, startup errors and stale
generations fail closed. After a failed claim check the supervisor's
generation and active session. After a failed update discard the private
store. See the [recovery probe](BENCHMARKS.md#workspace-batch-recovery).

## Native read-only workspaces

Wick offers disposable tmpfs and [persistent ext4](#persistent-disk-workspaces)
replicas. Both are explicit, read-only and host-authoritative. See
[continuous workspaces](#continuous-workspaces) for running watchers and
[bidirectional checkpoints](#bidirectional-checkpoints) for opt-in writeback.
For tmpfs start with an
empty stage, an image store and a separate disposable source directory.

```sh
work=$(mktemp -d /private/tmp/wick-native.XXXXXXXX)
mkdir "$work/stage" "$work/store" "$work/src"
echo example >"$work/src/input"
echo "$work/src"
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel/Image serve \
  "workspace-ro=$work/src" "store=$work/store"
```

In a second terminal set `DOCKER_HOST` from the probe and `source_dir` to
the absolute path printed above. Use Alpine and the stock Docker CLI.

```sh
docker run -d --name dev -v "$source_dir:/work:ro" alpine sleep 120
docker exec dev cat /work/input
echo changed >"$source_dir/input"
docker exec dev cat /work/input
docker stop -t 0 dev
docker rm dev
```

Only the exact authorized source and a read-only request are accepted.
Use `project-ro=` or `project-rw=` for traditional live access. Named
volumes retain their existing driver. One project grant can be active at
a time. There is no Python runtime dependency for the native path.

### What runs at each command

The [host coordinator](../src/wick/workspace/Workspace.zig) watches the pinned root and
up to 384 entries by default using macOS kqueue. It reopens changed files from the root
with confined path resolution and hashes their contents. It verifies
directory membership after atomic saves. Structural changes and uncertain
event batches trigger a full scan. Dirty pair-session work shares the
bounded image preparation worker, leaving libxev available to a sibling.
The single-service path scans on its session thread.

The [manifest](../src/wick/workspace/replica.zig) identifies a complete desired tree by
SHA-256. The guest compares its last committed digest before start and
exec. On a match it skips the body and source reads. Otherwise the
[guest launcher](../src/wick/workspace/replica_guest.zig) pulls changed files over the
private VirtioFS export, verifies their hashes and renames them into a
private tmpfs tree. The application sees only a read-only clone. A failed
apply prevents command execution. An invalidated marker forces a rebuild
on the next refresh. The guest commits locally before exec. Docker start
can already have returned, so callers must still check exit status.

The tmpfs limits are 4,704 entries including directories, depth 16, 255 relative path bytes, 4 MiB per file,
16 MiB combined data and a 48 MiB tmpfs per mounted replica. Budget
exhaustion fails closed. Crossing the watch budget or hitting the process
descriptor limit while opening an entry releases the partial watch set.
By default Wick then requires two matching full scans per command, with up to three
attempts. Only the directory chain and current file stay open during a
walk. A smaller tree can regain watches on a subsequent command. This
fallback trades command latency for bounded descriptors. Concurrent
writers can still change a file after verification.
Links and special files are unsupported. Ownership and permissions are
synthetic. No background sync, guest writeback or persistence. Already
running readers can observe intermediate changes across files.

### Native tmpfs measurements

M3 Pro, one vCPU, 256 MiB, ReleaseSafe and the Alpine digest from
[BENCHMARKS.md](BENCHMARKS.md). Milliseconds, median / p95 including
Docker CLI exec. The first two rows used pair mode and 30 rounds. Git
and TinyCC used serve mode and 20 rounds.

| Operation | Native replica | Guest-local |
| --- | ---: | ---: |
| Stat 256 files | 15.43 / 16.00 | 15.42 / 16.17 |
| Hash 256 files | 16.66 / 17.29 | 16.72 / 17.23 |
| Clean Git status | 14.26 / 14.92 | 14.41 / 15.00 |
| Dirty Git status | 14.32 / 14.86 | 14.32 / 14.92 |
| Rebuild one C unit | 18.09 / 18.90 | 17.69 / 18.25 |

Git measures a settled tree. The build edits the host immediately before
the timed command. A previous ordering let a reference exec absorb the
barrier. With corrected timing, full rehashing took 27.87 ms median.
The table uses incremental rehashing. The pair edit probe times Engine
exec creation through successful exit inspection including a guest shell
content check. Thirty 1 KiB in-place edits took 1.47 / 1.66 ms and atomic
saves took 1.76 / 2.01 ms. This includes command overhead. A separate
12 MiB refresh allowed a sibling exec to finish in 0.88 ms with 49 ms
remaining in the refresh request.

Reproduce with `zig build wick-cli` using the flags above and one of the
following argument lists after `-- zig-out/kernel/Image`. Use fresh CSV
paths and the [existing ARM64 tool set](PROJECTS.md#git-status-and-incremental-c-builds).

- `--native-workspace` and `--native-pair` for correctness and isolation
- `--workspace-recovery` for fault injection, cancellation and fallback at 512 entries
- `--workspace-scale` for 4,608 files with the default descriptor budget
- `--workspace-bulk` for the same budget with batched metadata discovery
- `--workspace-watched` for the same fixture with 4,704 watches. Use a shell
  with enough descriptors, such as `(ulimit -Sn 8192 && zig build ...)`.
- `--workspace-idle` for paired process CPU samples
- `--native-dev "$work/tools"` for Git and TinyCC
- `--architecture pair-workspace "$work/native.csv"` for stat, hash and edits

The [design below](#moving-the-coordinator-into-wick) includes later work.
This first implementation uses a content digest and local commit marker
instead of a sequenced transfer protocol with a separate host acknowledgement.

### Scaling to 4,608 files

The pair probe uses 96 directories of 48 distinct 1 KiB files. The
default budget selects two verified walks. The second arm passes
`workspace-watches=4704` immediately before `workspace-ro=...` to the
probe. This is an explicit ceiling on watched entries, excluding the
pinned root, queue and VM resources. Wick never raises the process limit.
The test verifies which path ran and checks file paths and content before
and after the edits. Entry 4,705 must fail without replacing the staged
manifest. Removing it must restore successful execution.

One ReleaseSafe pair on the same M3 Pro, in milliseconds. Initial publication
includes discovery, hashing and manifest publication. Cold time starts
after image pull and includes container startup and first Docker exec.
Warm CLI rows use ten samples each. Edits alternate in-place writes and
atomic replacements. The Engine row uses twenty in-place writes, timing
exec creation through exit inspection with a guest shell content check.

| Measurement | Default fallback | All entries watched |
| --- | ---: | ---: |
| Initial host publication | 112.62 | 55.90 |
| Cold through first exec | 813.63 | 767.40 |
| Clean CLI exec median | 122.81 | 13.02 |
| Edited CLI exec median | 128.59 | 17.53 |
| Verified Engine edit median / p95 | 114.19 / 119.77 | 5.11 / 5.26 |

Both arms read exactly 4,749,312 project bytes through VirtioFS, equal
to one tree and thirty changed files. This excludes staging traffic.
Project export usage peaked at three nodes and two cached descriptors.
The host scan allocation was 7,360,128 bytes and the staged manifest
was 183,386 bytes. A watched file edit patches its existing digest slot.
The guest compares the two sorted indexes in one linear pass. A changed
generation still transfers the full manifest. These changes avoid a
repeat sort and per-file searches during comparison, though this run
showed no clear CLI latency improvement from those changes alone.

The watched case still exceeds the 5 ms p95 goal. Retaining a descriptor
per file is impractical at 100,000 files. Prioritize bounded change
discovery and measure full-manifest processing before increasing the
entry cap again. The 4,096-node export was well below capacity here.

### Batched directory metadata

Pass `workspace-bulk` immediately before `workspace-ro=...` on the
`linux-smoke` command to opt in. Small workspaces retain vnode watches.
Above 384 entries, Wick still establishes the baseline with two matching
content scans. At subsequent command boundaries the
[metadata reader](../src/wick/workspace/WorkspaceBulk.zig) opens directories from the
pinned root, reads through EOF with macOS `getattrlistbulk` and checks
the entire namespace against the sorted manifest. It retains no entry
descriptors between commands. See [parallel scans](#parallel-scans-and-session-readiness)
for current bounds. The original timings below used one scanner.

Compare device, inode, size, mtime and ctime with the last hash. Reopen
changed regular files through the original confined root, check the link
count and verify the stamp again after reading. Missing attributes,
unsupported objects, duplicate names and namespace changes invalidate the
incremental pass. Full scans must succeed before the command can run.
Metadata equality is a cache assumption. Filesystems or editing methods
that can change contents without changing any of these fields can leave a
stale replica. Use the default content fallback when this is a concern.
Writers must be quiescent for a consistent multi-file result.

ReleaseSafe on the same Mac and fixture as above. The CLI edits now
restore the previous mtime after each same-size write or atomic save.
Milliseconds, ten CLI samples and twenty verified Engine edits per run.

| Measurement | Full scans | Bulk run 1 | Bulk run 2 |
| --- | ---: | ---: | ---: |
| Clean CLI exec median | 127.74 | 18.95 | 19.54 |
| Edited CLI exec median | 132.52 | 23.24 | 24.13 |
| Verified Engine edit median / p95 | 121.64 / 124.19 | 9.30 / 9.69 | 11.00 / 11.46 |

Both bulk runs rehashed 30 files across 30 timed edits. The second run
also checked a subtree rename and rejection of external hard links and
symlinks. The probe counted 44 successful metadata passes and four
fallbacks including the overflow case. Project reads totaled 4,798,464
bytes for initial population, the edits and 48 renamed files. These
numbers exclude manifest traffic. The 5 ms p95 goal remains open.

A separate host probe used the original FSEvents implementation on a
disposable directory. In three trials a create, write and close
followed immediately by a synchronous flush yielded zero path callbacks. The
next flush after a 10 ms sleep saw two callbacks each time. These are
sampling points, not a bound on event latency. An empty flush cannot
justify skipping reconciliation. Wick does not require a live stream.

### Host benchmark at 100,000 files

Run `zig build workspace-bench -Doptimize=ReleaseSafe` on Apple Silicon.
The [driver](../src/wick/harness/workspace_bench.py) creates disposable trees under
`/private/tmp` with 96 × 48 and 1,000 × 100 distinct 1 KiB files. Each
[Zig worker](../src/wick/workspace_bench.zig) uses the same metadata reader
and WR01 codec as Wick, compiled for 101,000 entries. The tmpfs runtime retains
its 4,704-entry limit. This benchmark runs entirely on macOS. It excludes
Docker, VM startup, transport, guest disk I/O and application execution.

Every round checks a clean tree and then one changed file. Twenty rounds
alternate in-place writes and atomic replacement with the prior mtime
restored. Python independently constructs the sorted WR01 body and
checks its digest against Zig after every edit. Zig requires exactly
one changed file, verifies both generations, decodes and compares them,
then checks the exact changed position. A final full walk rehashes every
file and must agree with the independent digest.

Two ReleaseSafe runs on the M3 Pro. Values are wall-clock milliseconds,
median / nearest-rank p95. The smaller fixture uses fixed-width names so
its manifest size differs slightly from the Docker fixture.

| Operation | 4,608 files, run 2 | 100,000 files, run 1 | 100,000 files, run 2 |
| --- | ---: | ---: | ---: |
| Clean discovery | 4.19 / 5.52 | 111.92 / 114.50 | 110.35 / 121.71 |
| Edit discovery | 4.25 / 5.34 | 111.93 / 113.39 | 110.01 / 120.34 |
| Read, hash and patch one file | 0.020 / 0.028 | 0.033 / 0.045 | 0.031 / 0.040 |
| Hash updated manifest | 0.07 / 0.08 | 1.60 / 1.64 | 1.59 / 1.63 |
| Verify and decode both generations | 0.75 / 0.80 | 18.27 / 18.55 | 18.19 / 18.58 |
| Compare indexes | 0.05 / 0.06 | 1.04 / 1.09 | 1.05 / 1.12 |
| Manifest stages combined | 0.88 / 0.93 | 20.94 / 21.21 | 20.82 / 21.28 |
| Edit total | 5.14 / 6.29 | 132.90 / 134.14 | 130.94 / 141.34 |

Totals use the individual round times. The timed edit begins at directory
inspection and ends at verified comparison. Saving the prior generation
for the in-memory simulation is outside the timer. The large tree's first
full walk took 1.64 s in both runs, followed by 26–28 ms to encode and hash
and 8–9 ms to map slots. The writer had just populated the tree, so these
are warm filesystem measurements.

**Original single-scanner resource budget.** The larger WR01 generation was 4,407,036 bytes
including its digest for ten-byte file paths. It would cross the staging
boundary again after every changed generation. The metadata reader
retained zero entry descriptors. The worker held the root and used at
most one extra directory or file descriptor during incremental discovery.

| Allocation at 101,000 entries | Bytes |
| --- | ---: |
| One Zig index | 5,656,008 |
| Bulk metadata reader | 6,522,032 |
| Worst-case WR01 body | 29,189,004 |
| Benchmark state including three indexes and two body buffers | 108,532,096 |
| Worker peak RSS from macOS getrusage | 110,772,224 |

Both worker sizes reserve the same capacity. RSS excludes Python and
does not predict the VM footprint. Extending the current fixed arrays
would budget roughly 75 MiB on the host and 70 MiB of guest apply scratch
before file storage. The guest uses 4 KiB pages. One page per 1 KiB file
alone would take about 391 MiB, beyond both the 48 MiB tmpfs and the
256 MiB test VM. A disk-backed replica is needed for the large guest test.

**Decision.** Whole-tree discovery accounts for about 84% of the measured
edit time. Even perfect discovery leaves full-manifest processing above
the 5 ms target. Test directory-level indexes and changed-record transfers
with a verified full rebuild on lost history before raising runtime limits.
Keep the full walk as the correctness reference.

### Recovery and idle behavior

The [pair probe](../src/wick/harness/replica_test.py) replaced only the disposable
staging manifest. A bad digest and an inconsistent source each stopped
exec with status 126. A running reader observed the deletion of a
128-file directory before the source mismatch. Restoring the original
manifest forced a rebuild even though its digest matched the last good
generation. The test compared sorted paths and SHA-256 hashes and checked
that the rejected command had no side effect.

In a second run within the same VM, PID 1 exited on sentinel deletion
during a 12 MiB refresh. The exec failed and a fresh container matched
the host. The probe then verified an edit at 512 entries. This exercises disposable
tmpfs recovery. The [disk test](#persistent-disk-workspaces) also covers forced VM loss.

The idle probe samples cumulative host VM process CPU time with macOS
`ps` over separate ten-second windows after one second to settle. It
checks a sleeping peer alone, then adds a sleeping container with a clean
256-file workspace, then edits one host file without issuing a command.
The staged manifest stayed unchanged until the next exec, which saw the
edit. Both runs showed 0.00 CPU seconds in each window at 0.01-second
display resolution. This measures command-boundary sync only. Continuous
watcher delivery will need its own idle measurements.

## Persistent disk workspaces

Storage B adds `workspace-disk` to `serve` and `pair`. Use a trusted,
private disk dedicated to Wick. It can also contain Wick named volumes.
One authorized project at a time owns `/image/cache/wick-replica-v1`,
a sibling of `wick-volumes` on the same locked ext4 disk. Selecting
another project replaces the cached tree on the next successful start.
The disk retains source data. Protect it like the host checkout.

### Run the disk probes

The [test driver](../src/wick/harness/disk_test.py) needs the ARM64 kernel, Docker CLI,
registry access, Git, npm and Python. These commands create a
fresh seed, then run each probe on its own disposable copy.

```sh
work=$(mktemp -d /private/tmp/wick-disk.XXXXXXXX)
mkdir "$work/stage" "$work/src" "$work/store"
zig run src/wick/runtime/disk.zig -- "$work/seed.ext4" 768
for mode in --workspace-disk --workspace-disk-large; do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
    -Dwick-volumes=true -Doptimize=ReleaseSafe -- \
    zig-out/kernel/Image "$mode" "$work/seed.ext4"
done
```

For a manual session, keep the working disk across boots. Use the same
Docker client commands as for tmpfs above. Stop and remove the service
before terminating Wick for a clean shutdown.

```sh
cp "$work/seed.ext4" "$work/data.ext4"
echo example >"$work/src/input"
echo "$work/src"
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Dwick-volumes=true -Doptimize=ReleaseSafe -- zig-out/kernel/Image pair \
  "volumes=$work/data.ext4" workspace-disk "workspace-ro=$work/src" "store=$work/store"
```

### Publication and recovery

The [host index](../src/wick/workspace/DiskWorkspace.zig) uses the same confined opens
and [batched metadata checks](#batched-directory-metadata) as the host
probe. It scans the namespace at every command boundary, retains no
entry watches and rehashes changed files. It needs a full rebuild on
membership changes or a failed incremental inspection. Paths are limited
to 255 bytes and 16 components. Caps are 101,000 entries including
directories, 128 MiB of file contents, 4 MiB per file and an 8 MiB WR01
body. Whichever limit comes first applies. Links and special files are
rejected. The bulk metadata assumptions and quiescent writer requirement
apply here as well.

The [WD01 header](../src/wick/workspace/disk_wire.zig) carries the base and target
hashes and up to 64 ordered file replacements with WR01 digest offsets.
The coordinator atomically publishes the header followed by the complete
WR01 fallback body. A warm guest with the matching base can read only
the header plus changed source files. The host still hashes and stages
the entire updated manifest locally. A ten-byte path needs a 151-byte
header for one replacement. This is a logical read size, excluding
filesystem framing and read-ahead.

For 16–64 file replacements that fit in 128 KiB including four bytes
per length, WD02 stages the file bytes already read and hashed by the
host. The checked header identifies the transport and byte count.
The packet follows the header in record order, then the complete WR01
body. No-change commands skip the packet. Full recovery skips it too.
If any member overflows the budget the whole delta uses WD01. Membership
changes and larger change sets retain the full reconciliation path.
See [transport measurements](#workspace-transport) for the threshold.

The [guest](../src/wick/workspace/disk_guest.zig) exposes only a read-only clone of the
tree. It removes the session's ready marker before mutation. It
checks changed file hashes before rename and verifies the path and record
kind before patching each index offset. It commits the filesystem before
publishing a new marker in private tmpfs. On every container start, missing
marker, base mismatch or full update, it hashes the cached index against
the desired generation, reads the recovery body when necessary and
rehashes the actual disk tree. The sorted comparison removes obsolete
children first and fetches only missing or changed files. A failed
refresh blocks the command. Already-running readers can see intermediate
file changes. The command-only mode has no background propagation.
Neither mode permits guest writeback.

### Guest results

ReleaseSafe, M3 Pro, one ARM64 Linux 6.12.121-wisp vCPU, Docker CLI
29.10.2, Alpine, 768 MiB ext4 seed, 1 KiB files and 96 or 1,000 source
directories. Readiness covers Docker run through the first successful
filesystem check in an already booted VM with the image available.
Four single-file edits alternate in-place writes and atomic saves,
restoring mtime. The edit row includes the Docker CLI and file read.

| Measurement | 4,608 files | 100,000 files |
| --- | ---: | ---: |
| Initial readiness | 0.826 s | 16.692 s |
| Fresh VM with cached disk | 0.331 s | 4.996 s |
| Fresh VM after forced loss | 0.328 s | 5.008 s |
| Edit range | 29.37–30.23 ms | 168.21–172.04 ms |
| First boot project bytes including four edits | 4,722,688 | 102,404,096 |
| Recovery project bytes | 1,024 | 1,024 |

The host index including batch and scan buffers occupies 52,666,896 bytes. Compile-time checks cap
it at 52 MiB and cap guest audit and file buffers together at 32 MiB.
These bounds exclude the VM, kernel caches and other process allocations.
A deep full walk holds at most the pinned root, a directory iterator at
each level and the current file. Warm scans use at most six transient directory
descriptors at a time. The first large run peaked at three project export
nodes and two cached export descriptors, independently of the host index.

The second boot injected a full generation that removed one file before
a digest mismatch. Exec returned 126, a running reader observed the
deletion and a named-volume create forced an ext4 journal commit. The
driver killed the VM process and started a third VM on the same disk.
Both sizes restored exactly one file and matched the independent sorted
path and SHA-256 reference. This covers VM process loss after a partial
apply. Physical host power loss was not tested.

A fourth boot on the smaller fixture restored 128 modified files with
Git checkout and installed a 128-module local package using offline npm
with scripts disabled. Docker exec plus full tree verification took
136.75 ms and 198.28 ms respectively. End-to-end times including the
host operation and independent reference hashing were 289.69 ms and
690.67 ms. These are single observations. The 5 ms edit p95 goal
remains open. Profile discovery, local publication and durability costs
separately before changing the default.

## Workspace transport

Use the stage and 768 MiB ext4 seed from [the disk probes](#run-the-disk-probes).
The benchmark uses the pinned Linux 6.12.121 build with three extra options.
Run with an ARM64 BuildKit builder. The normal kernel stays unchanged.

```sh
mkdir "$work/input"
cp guest/kernel/Dockerfile guest/kernel/packages.sha256 guest/kernel/wisp.config "$work/input/"
printf '\nCONFIG_UIO=y\nCONFIG_UIO_PDRV_GENIRQ=y\nCONFIG_EXT4_FS_SECURITY=y\n' >>"$work/input/wisp.config"
docker buildx build --target stream-runtime --platform linux/arm64 --output "type=local,dest=$work/uio" "$work/input"
(cd "$work/uio" && shasum -a 256 -c <<'SUMS'
e24875561e8e24bef79c9238531d771783c46b7f77ccaf7df3084ec3068eec73  Image
be0fff5390feea62f443d8987f64efa74febe94533709519518be5eb58fbaece  config
SUMS
)
for mode in --workspace-transport --workspace-transport-large; do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
    -Dwick-volumes=true -Doptimize=ReleaseSafe -- \
    "$work/uio/Image" "$mode" "$work/seed.ext4"
done
```

The [driver](../src/wick/harness/transport_test.py) boots one fresh VM per transport
with the same reserved memory, image fixture and disk seed. Each run cycles
through 1, 16 and 64 edits to 1 KiB files. Docker exec checks every changed
byte in Linux. Discard one warmup per width, then report 20 samples per
width, with nearest-rank p95. These are command barriers with a full host
metadata scan. Follow and writeback are disabled.

- `files` reads each replacement through the read-only export.
- `bundle` reads one staged packet after the header.
- `shared` uses the same packet on the [reserved pages](../guest/ring.dts).
  A PAGE session has one project owner. The stopped vCPU owner copies
  the length and packet immediately before issuing the M exec serial.
  PID 1 snapshots it before fork through a validated UIO mapping excluded
  from children. Only one exec can hold the grant. A cancelled transfer
  without a snapshot can use full reconciliation on retry.

All three modes stage the complete recovery manifest and use identical
digest checks, ext4 commit order and exec acknowledgement. Host timers
cover discovery including changed-file reads and hashing, WR01 hashing,
and atomic publication. Guest timers cover opening and decoding the header
including inline reads, individual source reads, UIO snapshot and durability
(marker invalidation and final commit). Guest total includes application
of the delta. The combined column sums host phases and guest total per
sample, excluding dispatch and the host copy to shared pages. CLI wall
time includes dispatch, diagnostics, process startup and verification.
The driver prints microseconds. The table shows medians in milliseconds
and includes p95 for CLI wall time. Each phase has its own median.
Run order and differences in filesystem commit time can affect both
tails and totals. Compare the transfer columns directly.

| Files | Edits | Mode | Scan | Hash | Stage | Header | Reads | Copy | Sync | Guest | CLI median / p95 |
| ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4,608 | 1 | files | 8.50 | 0.08 | 0.30 | 0.09 | 0.15 | 0.00 | 7.44 | 7.76 | 31.55 / 31.87 |
| 4,608 | 1 | bundle | 8.58 | 0.08 | 0.29 | 0.10 | 0.00 | 0.00 | 6.95 | 7.12 | 30.96 / 31.50 |
| 4,608 | 1 | shared | 8.55 | 0.08 | 0.28 | 0.09 | 0.00 | 0.00 | 7.10 | 7.26 | 31.20 / 31.91 |
| 4,608 | 16 | files | 8.05 | 0.08 | 0.28 | 0.09 | 1.77 | 0.00 | 7.50 | 9.86 | 33.37 / 34.18 |
| 4,608 | 16 | bundle | 8.04 | 0.08 | 0.29 | 0.11 | 0.00 | 0.00 | 7.22 | 7.76 | 31.19 / 32.15 |
| 4,608 | 16 | shared | 8.00 | 0.08 | 0.27 | 0.09 | 0.00 | 0.01 | 7.00 | 7.53 | 31.16 / 32.67 |
| 4,608 | 64 | files | 8.50 | 0.08 | 0.28 | 0.10 | 6.88 | 0.00 | 8.71 | 17.59 | 41.85 / 42.81 |
| 4,608 | 64 | bundle | 8.53 | 0.08 | 0.29 | 0.13 | 0.00 | 0.00 | 7.34 | 8.99 | 33.06 / 33.70 |
| 4,608 | 64 | shared | 8.46 | 0.08 | 0.26 | 0.10 | 0.00 | 0.04 | 7.25 | 8.90 | 33.02 / 33.64 |
| 100,000 | 1 | files | 167.87 | 1.72 | 0.79 | 0.13 | 0.18 | 0.00 | 7.30 | 7.73 | 193.52 / 200.47 |
| 100,000 | 1 | bundle | 167.22 | 1.72 | 0.79 | 0.18 | 0.00 | 0.00 | 7.15 | 7.40 | 192.41 / 204.86 |
| 100,000 | 1 | shared | 170.88 | 1.72 | 0.77 | 0.17 | 0.00 | 0.00 | 7.33 | 7.58 | 196.20 / 199.56 |
| 100,000 | 16 | files | 165.58 | 1.73 | 0.77 | 0.13 | 2.30 | 0.00 | 7.44 | 10.20 | 194.69 / 204.53 |
| 100,000 | 16 | bundle | 166.68 | 1.71 | 0.78 | 0.19 | 0.00 | 0.00 | 7.37 | 8.07 | 192.35 / 199.31 |
| 100,000 | 16 | shared | 169.80 | 1.73 | 0.81 | 0.16 | 0.00 | 0.01 | 7.47 | 8.08 | 196.05 / 198.86 |
| 100,000 | 64 | files | 169.33 | 1.72 | 0.82 | 0.16 | 7.53 | 0.00 | 8.87 | 18.82 | 205.54 / 214.84 |
| 100,000 | 64 | bundle | 168.70 | 1.72 | 0.78 | 0.20 | 0.00 | 0.00 | 7.12 | 9.14 | 195.73 / 202.16 |
| 100,000 | 64 | shared | 170.71 | 1.72 | 0.78 | 0.16 | 0.00 | 0.04 | 7.88 | 9.91 | 198.70 / 204.02 |

At 64 edits the batch eliminated 6.88–7.53 ms of source reads, with
less than 0.05 ms additional median header time. At 16 edits it saved
1.77–2.30 ms of reads. Use 16 as the smallest measured multi-file case.
Widths 2–15 and larger file sizes remain unmeasured. A single source
read cost under 0.2 ms while durability took about 7 ms. Keep WD01 for
small counts. Shared pages gave no consistent improvement over staging
the packet. Keep them opt-in for profiling. On 100,000 files the scan
alone took 166–171 ms. Reducing that cost requires preserving command
freshness even when watch events arrive late or go missing.

### Stock kernel verification

The ReleaseSafe disk probe added a 16-file inline edit after four single
edits. First-boot project reads stayed at 4,722,688 and 102,404,096 bytes.
Each forced-loss recovery restored one KiB and matched the whole tree.
The 4,608-file probe also served an unchanged exec from the header alone,
refused to run a command with a corrupt new packet, reconciled without a
ready marker, and verified Git checkout and offline npm install outputs.

The 4,608-file follow probe observed in-place and atomic save p95 of
13.94 and 14.00 ms with no measurable VM process CPU over ten idle seconds.
It covered burst delivery, invalid-source rejection, sibling progress and
restart. The separate checkpoint probe passed conflict, interrupted
publication and lost-VM recovery checks. These results leave the 5 ms
propagation goal open.

## Parallel scans and session readiness

Each command still checks every indexed directory. The caller enumerates
the root, then partitions the sorted index into up to six contiguous ranges.
It adds one helper per 768 entries up to five, skipping helpers when the
root accounts for every entry. Each scanner has a 32 KiB buffer and two
private bitsets. It opens one directory at a time using the same confined
flags. Each basename belongs to exactly one parent. After joining all
helpers, the caller checks the total number of unique records and merges
the changed slots. A failed spawn runs its range inline. A failed scan
invalidates the result and triggers the existing content walk. Skewed
trees can leave most work on one scanner.

At 101,000 entries the metadata reader occupies 6,824,872 bytes. Helper
stacks reserve up to another 5 × 256 KiB. No worker outlives the scan.
This exchanges some CPU concurrency and memory for lower wall time.

The ready digest is valid only inside a running service. It lives on a
private 16 KiB, four-inode tmpfs mount outside the read-only tree. Refresh
and exec helpers join that mount namespace and serialize on the same
ext4 directory lock. They invalidate the digest before mutation, commit
the tree and index with `syncfs`, then atomically rename the digest into
place. A killed helper leaves the old tree intact, a missing digest, or
an already committed generation. A fresh namespace always audits the disk.
No persistent marker is trusted. Named volumes and bidirectional checkpoints
retain their existing durability rules.

Repeat the [transport probe](#workspace-transport) on the same Mac
and UIO kernel. Compare to d999782 above. Rows use individual reads
for one edit and the staged packet for 16 and 64 edits, matching the
default policy. Values are milliseconds. Scan and sync are medians.
CLI spans Docker exec through verification of every edited byte.

| Files | Edits | Scan | Sync | Previous CLI median / p95 | New CLI median / p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4,608 | 1 | 3.40 | 3.57 | 31.55 / 31.87 | 21.64 / 22.09 |
| 4,608 | 16 | 3.16 | 3.62 | 31.19 / 32.15 | 21.67 / 21.98 |
| 4,608 | 64 | 3.70 | 3.68 | 33.06 / 33.70 | 23.57 / 23.90 |
| 100,000 | 1 | 61.25 | 3.82 | 193.52 / 200.47 | 83.01 / 91.76 |
| 100,000 | 16 | 63.20 | 3.90 | 192.35 / 199.31 | 85.40 / 89.91 |
| 100,000 | 64 | 63.72 | 3.91 | 195.73 / 202.16 | 87.60 / 91.77 |

Both stock-kernel recovery probes verified all files after a partial
apply and forced VM loss. Each fetched just the missing 1 KiB file.
Corrupt packet rejection, offline npm install, Git checkout and the
separate writeback conflict and recovery checks also passed.

Continuous follow on 4,608 files measured 13.00 ms p95 in place and
14.03 ms p95 for atomic saves. Idle CPU was below measurement resolution
over ten seconds. A watcher can see the rename before the final commit.
These timings still miss the 5 ms target. Measure event delivery,
scheduling and observation separately before attributing the delay to
any one stage.

## Continuous workspaces

For Storage C, substitute `workspace-follow` for `workspace-disk` in the
[manual pair session](#run-the-disk-probes). Keep the Docker bind read-only.
Use a stable, absolute project root outside the stage and store. This mode
needs macOS FSEvents access. Subscription failure aborts startup. Ordinary
VirtioFS binds, tmpfs replicas and command-only disk sessions retain their
existing contracts.

### Delivery and recovery

- The [Zig event feed](../src/wick/host/Feed.zig) subscribes to macOS FSEvents
  before the initial scan. Batches over 256 events and dropped events
  trigger a rescan. The workspace copies up to 64 validated names and
  signals one socket byte. Shutdown stops and invalidates the stream and
  drains its serial queue before the workspace closes the socket.
  [libxev](../src/wick/engine/HostLoop.zig) schedules one background worker. It can
  prepare the next atomic publication during guest apply. Dispatch still
  waits for the preceding acknowledgement. Events during a scan accumulate
  for another pass. No periodic scan runs while idle.
- [Recent file watches](../src/wick/workspace/RecentWatches.zig) duplicate descriptors
  after confined reads of small change sets. Up to 32 slots rotate on
  insertion. Reopening an existing path updates its watch in place.
  A blocking kqueue thread forwards only the remembered relative name.
  Generation tags discard stale notifications after slot reuse. Removal
  and rename retire watches. Registration failure, eviction and dropped
  supplemental hints leave the independent FSEvents stream active.
  The reverse half of the notification socket wakes the thread on teardown.
  Join it before closing the queue, watch descriptors and socket pair.
- Each walk slot stores both its byte count and sorted index position in
  the original eight bytes. Iterate the changed bitset and sort up to 64
  positions before emitting a delta. Larger patches update the full body
  without sorting. The host still hashes and publishes all WR01 bytes
  when the digest changes.
- The [index](../src/wick/workspace/DiskWorkspace.zig) uses event names only as lookup
  keys. Opens use indexed paths below the pinned directory. A known file
  gets rehashed. For an unrecognized temporary sibling Wick checks the
  parent directory including missing children. Ambiguous membership
  requires broader inspection. Lost history, overflow, lock contention
  or invalid paths invalidate the index and force a rebuild. The host
  serializes publications with start and exec scans. Those scans still
  inspect the whole namespace independently of notifications.
- Wick's private pair protocol sends one `1 R <slot>` after publication.
  The [guest service](../src/wick/guest/service.zig) waits for startup, forks a
  tracked mount-namespace helper and replies `1 r <slot> +` or
  `1 r <slot> !` with normal line termination and slot acknowledgement.
  The helper runs no application code. An exclusive lock on the private
  replica directory serializes its apply with exec refreshes. The lock
  ends before application execution. Exit retires unsent requests and
  reaps the helper. Shutdown joins workers and drains the callback queue
  before closing workspace descriptors.
- Two retries follow a failed guest apply. Host scans retry transient
  entry changes up to twice. Persistent failures log a warning and wait
  for new events or a command barrier. Unsupported entries block admission.
  Silent stream stalls can delay changes until a barrier. Restart after
  moving the project root. Applications should watch the parent and
  reopen files after replacement. Open descriptors can retain old bytes.
  Changes may coalesce and multiple files do not change atomically.

### Save-to-observation measurements

Use the [disk probe setup](#run-the-disk-probes) with these modes. The
[driver](../src/wick/harness/continuous_test.py) seeds a local ARM64 test image and
runs a blocking Linux inotify reader under the stock Docker CLI.

```sh
for mode in --workspace-continuous --workspace-continuous-large; do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
    -Dwick-volumes=true -Doptimize=ReleaseSafe -- \
    zig-out/kernel/Image "$mode" "$work/seed.ext4"
done
```

ReleaseSafe, one ARM64 Linux vCPU, disposable ext4 disk. Times in ms
from before the host write to reading a unique value from container logs.
These upper bounds include guest reopen, logging and Engine polling
(0.5 ms sleep on the smaller tree and 2 ms on the larger tree). No exec
or application polling drives the measured refreshes. Each row uses 20
samples and nearest-rank p95. The small final run included an idle sibling.

| Files | Save | Median | p95 | Initial full metadata scan p95 |
| ---: | --- | ---: | ---: | ---: |
| 4,608 | In place | 12.99 | 15.50 | 20.53 |
| 4,608 | Atomic rename | 13.08 | 15.67 | 20.35 |
| 100,000 | In place | 48.04 | 64.23 | 157.31 |
| 100,000 | Atomic rename | 50.79 | 58.62 | 155.26 |

The initial implementation scanned the whole namespace per wake.
Both final runs reported 0.00 process CPU seconds in a separate ten-second
idle window at 0.01 s resolution. This excludes system daemon CPU.
Both verified rename away, recreation, restored mtime, convergence after
64 replacements, a foreground barrier, propagation during a held exec,
restart and shutdown. The smaller run also rejected a symlink, verified
sibling progress and observed repair. Unit tests inject dropped history
and queue overflow. These measurements predate the changes below.

### Recent file latency

The same driver now selects `workspace-follow-trace` for diagnostic
timestamps. Normal `workspace-follow` has no tracing. End-to-end samples
use a monotonic clock and verify unique bytes through the logs API.
Diagnostic splits use host wall time and match ordered events inside
each sample. Coalesced or overlapping saves can obscure attribution.
The report prints how many windows matched. Treat splits as estimates.

On the 4,608-file fixture, the FSEvents-only baseline spent 9.97 ms
median waiting for the first hint. Asking for zero stream latency still
took about 10 ms. Direct vnode hints arrived within 0.14 ms median on
both save types in the final run. Wick overlaps host preparation with
the preceding guest commit. [Mapped disk flushes](EMBED.md) now cover
dirty host pages instead of repeatedly syncing the entire 768 MiB image.
The guest still commits ext4 before acknowledging each apply.
Repeating the 4,608-file transport probe with individual reads for
one edit reduced the median durability phase from 3.57 to 0.43 ms
and median verified Docker exec time from 21.64 to 18.83 ms.

Repeated saves to one file on the same Apple Silicon host, stock kernel,
ReleaseSafe, 20 samples per row. The first in-place edit warms the watch
for the subsequent edits including the rename series. With 20 samples
nearest-rank p95 excludes the slowest observation. The first save to a
new or evicted file still depends on the tree feed.

| Files | Save | First ms | Median ms | p95 ms | Max ms |
| ---: | --- | ---: | ---: | ---: | ---: |
| 4,608 | In place | 12.961 | 0.874 | 1.606 | 12.961 |
| 4,608 | Atomic rename | 1.026 | 0.970 | 3.538 | 3.618 |
| 100,000 | In place | 284.483 | 6.101 | 11.294 | 284.483 |
| 100,000 | Atomic rename | 6.651 | 8.385 | 11.118 | 13.381 |

Both runs recorded 0.00 process CPU seconds over ten idle seconds and
passed the recovery checks above. The smaller run matched 20 windows
per save type. The larger one matched 20 in-place and 14 rename windows.
Large-tree publication still took 4.06 and 3.41 ms median respectively.
The log poll added 1.47 and 1.85 ms. Those splits do not explain the
first large save. Isolate startup work and first delivery before drawing
conclusions about new files. The large tree still misses both targets.

## Bidirectional checkpoints

Storage D is a separate opt-in mode for bounded content trees. For
immediate visibility in both directions keep using writable VirtioFS
binds. For running read-only watchers use `workspace-follow`.

### Run and recover

Start with the [disk probe setup](#run-the-disk-probes). Keep a dedicated
disk, project and private state directory together across boots. State
must be owned by the current user, inaccessible to group and others, on
the project filesystem and outside the project, stage and store. Wick
locks the project and state directories and checks the stored identity
against the host device, directory inodes and disk inode. Use a fresh
stage for each VM. Never discard state or swap disks to resolve a conflict.

```sh
mkdir -m 700 "$work/state"
cp "$work/seed.ext4" "$work/writeback.ext4"
echo initial >"$work/src/input"
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Dwick-volumes=true -Doptimize=ReleaseSafe -- zig-out/kernel/Image pair \
  "volumes=$work/writeback.ext4" "workspace-state=$work/state" \
  "workspace-rw=$work/src" "store=$work/store"
```

In another terminal set `work` to the same absolute directory and export
the printed `DOCKER_HOST`. Checkpoint once before the first project mount.
Stop both services before every sync. Wait for HTTP 200 each time.

```sh
wick_checkpoint() {
  curl --fail-with-body --unix-socket "${DOCKER_HOST#unix://}" \
    -X POST http://localhost/wick/workspace/sync
}
wick_checkpoint
docker pull alpine
docker run -d --name dev -v "$work/src:/src" -w /src alpine sleep 120
docker exec dev sh -ec 'cat input && echo edited >output'
docker stop -t 0 dev
docker rm dev
wick_checkpoint
cat "$work/src/output"
```

Only an explicit checkpoint propagates changes. Starts, execs, stops
and VM shutdown never merge a project. A successful stop in this mode
flushes ext4 before reporting exit. A crash during a running application
can still lose its unsynced writes.

- A checkpoint compares the last acknowledged base, actual host tree and
  actual guest tree. Identical results converge. A single changed side
  wins, including deletion. Rename is delete plus create. Divergence on
  any path rejects the entire plan before publication. HTTP 409 reports
  an error, a path when available and any undo archive. Inspect the guest
  with the same bind, save both versions outside the project, reconcile
  them to matching contents or restore one to base, stop and retry.
- For an interrupted checkpoint reconnect to the same disk and state,
  then repeat the POST before editing. A host-verified `pending` snapshot
  identical to the guest completes a lost acknowledgement. Otherwise
  Wick compares the actual endpoints again using the previous base.
  A leftover `plan` never authorizes replay. A racing edit or I/O error
  during publication can leave a partially updated host tree.
- Each checkpoint that displaces host files retains an `undo-*` directory
  under state. The response identifies it. Inspect these directories even
  if the client disconnected. `paths` maps zero-based numbers to original
  paths, `before` contains the prior host snapshot and numbered entries
  hold displaced inodes. On a failed exchange a numbered entry can still
  contain staged bytes. Inspect before restoring. Keep writers quiescent
  during sync. A late write to an old descriptor can land in the archive
  after success. Archives contain source data and accumulate until
  manually retired.

### Protocol and bounds

The private pair handshake `1 SYNC` enables checkpoints on the existing
volume channel. `1 V W init` or `1 V W scan` exports a guest snapshot.
`1 V W apply` acknowledges the export and requests installation when the
guest differs. `1 V +` reports success, `1 V C` a case collision and
`1 V !` another guest failure. All lines end in LF. The [agent](../src/wick/workspace/writeback_guest.zig)
builds a fresh ext4 tree, syncs it, exchanges directories atomically and
syncs again. Only the private transfer directory is writable through
VirtioFS during export. Neither state nor the real host project is mounted
in Linux. The [host](../src/wick/workspace/Writeback.zig) uses confined opens, exclusive
creates and atomic exchanges, checks displaced contents and verifies the
whole result before advancing the journal.

[WB01](../src/wick/workspace/checkpoint.zig) carries complete checksummed snapshots.
Each tree allows 4,704 entries, 16 levels, 255 relative path bytes,
4 MiB per file and 16 MiB total file contents. Names are printable ASCII
without colons. Case aliases, links and special files are rejected.
Resolve file/directory type changes with separate deletion and creation
checkpoints. Content and directory membership synchronize. Ownership,
timestamps, executable bits, ACLs and extended attributes do not. New
and replaced host files use private permissions. Budget for full
snapshots, two guest trees and retained host archives. This mode does
not inherit the 100,000-file read-only capacity.

### Verification

```sh
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Dwick-volumes=true -Doptimize=ReleaseSafe -- zig-out/kernel/Image \
  --workspace-writeback "$work/seed.ext4"
```

The [four-boot probe](../src/wick/harness/writeback_test.py) uses Docker and Alpine
on ARM64 Linux. It verified independent edits, nested creation/removal,
edit/edit, delete/edit, rename/edit, case collisions and explicit conflict
resolution. It killed the VM process after a stopped service's unexported
edit and again after host publication before acknowledgement. Both
recovered on reboot. Pure tests cover malformed snapshots, the merge
matrix, racing saves, held descriptors, corrupt bases and lost replies.
Physical power loss remains untested.

## Original Python-coordinated experiment

Keep Docker bind mounts live on VirtioFS. Offer a separate synchronized
workspace only after testing larger trees, arbitrary editors and recovery.
This experiment gives Linux an ordinary directory in the container's
tmpfs-backed OverlayFS upper. The guest reads files locally. The host
checks for changes at explicit command boundaries. This baseline used a Python coordinator and a fixture helper.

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

The [Python coordinator](../src/wick/harness/workspace_test.py) watches each tracked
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

The [Zig guest helper](../src/wick/harness/workspace_probe.zig) verifies the digest,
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

The native experiments above cover discovery, ext4 persistence, idle CPU,
background visibility, checkpoint conflicts and [delta transport](#workspace-transport).
Retain the live bind control and compare equivalent visibility
guarantees before claiming parity with Kiri or Colima.

## Moving the coordinator into Wick

Design targets for [the storage milestones](PLAN.md#storage-milestones). First ship an explicitly selected, host-authoritative, read-only
workspace for commands. Keep writable binds on VirtioFS. A user opts in
for one exact authorized host root when starting Wick. The ordinary Docker
client still supplies a read-only bind at container creation. Reject a
writable request against this grant. Never infer synchronization from a
path prefix or silently change the visibility contract on error.

### Mount selection

Separate the Docker request, the host grant and the guest mount source.
In [mount.zig](../src/wick/container/mount.zig), replace the internal project boolean
with a Zig tagged union, after validating the original Docker fields.

| Selected source | Owner of authoritative bytes | Guest attachment |
| --- | --- | --- |
| Live bind | Host | Existing VirtioFS subtree |
| Synchronized bind | Host | Private read-only replica on guest ext4 |
| Named volume | Guest | Existing persistent volume directory |

Keep the Docker source path for inspection on the host. Only send a
validated selector and opaque replica ID to the guest. Keep workspace
storage outside the named-volume namespace so listing and removing
volumes cannot expose or delete replicas. Image layers and the container's
OverlayFS upper remain separate from mount selection. Start with one
mount per container. Later allow a bounded list with non-overlapping
targets so a read-only source tree can coexist with writable build caches.

### First end-to-end milestone

1. **Zig coordinator.** One Wick session owns a pinned root, a bounded
   index of last acknowledged files, a watcher and at most one pending
   publication. Start watching before scanning. Reconcile changes
   observed during the scan. Use explicit ceilings on entries, path bytes,
   descriptors, dirty records and transfer bytes. Exceeding the watch
   budget selects a verified scan. Exceeding storage limits returns an
   error. Use root-relative confined opens and reject links as for live
   binds. Do not retain a copy of every source file in host memory.
2. **Wire and apply.** Move batch encoding and decoding into one Zig module
   imported by host and guest, with independent byte fixtures. Add a
   session epoch, base and target generations, sequence numbers, lengths
   and digest. Split large transfers into bounded chunks. Stage bytes over
   the private existing transfer path. Use Wick's control channel for
   commit and acknowledgement. Move the helper out of the workload into
   the guest agent. Only the agent mutates the replica. Reuse the detached
   mount and read-only enforcement in [volume_guest.zig](../src/wick/volumes/volume_guest.zig).
   The application never sees the staging directory or control records.
3. **Admission.** Before start and exec start, capture the requested
   workspace generation. Wait for the guest to acknowledge it before
   dispatching the process. Queue scans and hashing on a bounded worker
   following [HostLoop](../src/wick/engine/HostLoop.zig)'s completion model. Keep
   the control channel on its existing owner. Apply the same rules in
   single-service and pair sessions. Unrelated container requests must
   continue to make progress. On timeout fail the waiting command.
   Never run it against known-stale data or replay an application command.
4. **Lifetime.** The coordinator owns pending bytes through acknowledgement.
   Reject wrong epochs and gaps. A duplicate of the last committed batch
   returns its acknowledgement only if the digest matches. On disconnect
   drop the waiter and finish or invalidate the transfer. Stop admission,
   cancel pending work, join the worker, then release descriptors and
   storage. Treat a new VM or a partial publication as unverified. Rebuild
   disposable state before reuse. Persistent bytes alone prove nothing
   about freshness.

The first contract covers commands at a synchronization boundary. An
already-running process can observe per-file replacement and intermediate
states across files. It has no guaranteed refresh until the next boundary.
For a stable multi-file build, pin an immutable generation for that build
or require quiescent writers. A successful watch drain alone cannot prove
a globally consistent snapshot. For long-running watchers choose live
binds or [continuous workspaces](#continuous-workspaces).

**Acceptance.** Run a stock Docker container with an explicitly synchronized
source mount using Zig alone in both runtime processes. Keep Python as an
independent test driver. Compare the Zig path against the fixture, live
bind and local control with identical files. Require correct Git and build
outputs, denied guest writes, lost event and acknowledgement recovery,
mid-transfer cancellation, bounded memory, restart after partial apply,
and sibling exec during a rescan. Verify a no-change exec sends no source
bytes and a single edit sends only its delta. Track median and p95 including
the barrier, idle CPU and initial scan time. Target warm medians within
10% of local and single-edit p95 below 5 ms on the original small fixture.

### Gates for expanding scope

- Preserve the [disk recovery checks](#persistent-disk-workspaces) at 4,608
  and 100,000 files. Retain the full comparison after lost history and the
  independent checksum check for checkouts and offline installs.
- Preserve the continuous inotify and idle checks above. Measure
  transfer time separately before replacing staging with shared
  memory. Keep the same apply and acknowledgement protocol across transports.
- Preserve the [writeback tests](#bidirectional-checkpoints) when changing
  transport. Keep automatic live writeback disabled. It requires a way to
  coordinate running writers and handle open descriptors across replacement.
