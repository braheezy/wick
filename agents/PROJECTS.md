# Live project binds

Use a disposable project and a trusted ARM64 image. A writable grant lets
the container change or delete host files. Keep secrets and private state
outside the project. Use a separate staging directory and image store.

## Managed Mac binds

The managed engine accepts binds below the user's home, `/Volumes` and
`/private/tmp` (including `/tmp`). Only trusted clients should have access
to the per-user socket. Avoid putting secrets in shared directories.
An explicit engine project grant replaces these defaults.

Each running container has up to eight independent bind trees. Bind
sources are checked during create and pinned at start. An opaque tag
derived from the slot and mount position names each tree in the guest.
For a file bind the guest can look up just that basename. The filesystem
worker selects a tree by FUSE node ID. Each tag has a separate ID range
and advances its generation on reuse, including after failed starts.
The lifecycle worker removes each tree under the filesystem lock before
closing its descriptors on exit. The VM session releases any remaining
trees after all workers join.

Run `python3 src/wick/compose/sharing_test.py /opt/homebrew/bin/wick`
with the Docker CLI installed to test several sources, concurrent projects,
read-only and writable mounts, live edits and explicit grants in a disposable
home. One fixture uses `network_mode: none` to avoid the single bridge limit.

## Reproduce on Apple Silicon

Build the [paired kernel](KERNEL.md#shared-generation-experiment) with
`zig build kernel-generation` and install Docker CLI and Python 3. The live
tests pull Alpine and create a fresh store and project for each invocation.

```sh
work=$(mktemp -d /private/tmp/wick-project.XXXXXXXX)
mkdir "$work/stage" "$work/store" "$work/project"
for mode in --project-ro --project; do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
    -Doptimize=ReleaseSafe -- zig-out/kernel-generation/Image "$mode" || exit 1
done
```

For manual use, start Wick in the same shell. Choose `project-ro` to cap
the grant at read-only. A writable request then fails at container creation.

```sh
echo before >"$work/project/source"
echo "$work/project"
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel-generation/Image serve \
  "project-rw=$work/project" "store=$work/store"
```

In a second shell export the printed `DOCKER_HOST` and change into the
printed project directory. Stop Wick with Ctrl-C after the runs.

```sh
docker run --rm -v "$PWD:/workspace" -w /workspace alpine ls
docker run --rm --mount "type=bind,source=$PWD,target=/workspace,readonly" \
  -w /workspace alpine cat source
```

## Boundaries

- Wick pins one export per session. A service can [combine mounts](COMPOSE.md#service-mounts)
  of that directory, existing subdirectories, regular files and named volumes.
  The host checks descendants relative to the pinned descriptor with
  `O_NOFOLLOW_ANY` and `O_RESOLVE_BENEATH`. The guest opens each component
  without following links. Launch records carry only relative selectors and
  guest targets. Docker inspect reconstructs the host paths.
- A writable host grant is active only while at least one service holds a writable
  bind. The guest applies read-only flags to each detached mount before
  attaching it. A read-only alias protects that path. Another writable
  view of the same files can still change their contents.
- The host pins separate roots for staging and project files. Each has
  4,096 node slots, 128 cached descriptors and eight directory streams.
  The worker checks the active grant on each mutation. The guest clones
  the selected tree before chroot and attaches it through directory handles
  with device nodes, setuid and execution disabled.
- Writable binds support file creation, truncation, positional writes,
  fsync, rename, unlink, mkdir and rmdir. New files use host mode 0600
  and new directories use 0700. For nested mkdir, Wick stages a directory
  under a temporary name at the pinned root, then renames it beneath that
  root without following symlinks or replacing an existing name. Guest
  ownership is synthetic. chmod, timestamp updates, links and executable
  mappings are unsupported. Filesystem capacity and available space come
  from the mounted Mac filesystem via FUSE STATFS.
  Name matching within a directory follows the host filesystem.
- Path walks reject symlinks. Project lookups reject multiply linked files.
  An already open file remains pinned across replacement. Avoid moving
  private trees into the grant or linking open project files elsewhere.
- The [balanced cache](NOTES.md#balanced-live-binds) validates large
  reads on read-only descriptors. Guest writers use direct I/O. A silent
  host mapped edit may remain stale until the one-second expiry. Use
  `project-rw-direct` or `project-direct` for strict writable or read-only
  access respectively. The probe checks restored timestamps, concurrent atomic
  replacement, denied writes, traversal and reuse without a bind.

## Persistent source mount

[PID 1](../src/wick/agent.zig) owns `/image/src` for the lifetime of an image
session, including ordinary paired sessions. It makes propagation private
before mounting, starts launchers in private namespaces and unmounts after
the session owners have reaped their children. The fixture, PAGE and SYNC
protocols keep their own mount lifetimes. [Guest volume setup](../src/wick/volumes/volume_guest.zig)
clones only the granted subtree before chroot. A subsequent unbound
container has no project path. Wick still accepts one pinned project per
session. Pool services can share that export. The first active service opens
the lease and the last closes it. When the last writer exits, remaining
readers retain read access. Shared access applies to live binds only.

Serial `project-ro` and `project-rw` use automatic validation with the
paired image. Stock images and pooled sessions keep direct reads.
The original [cache benchmark](BENCHMARKS.md#persistent-mount-results)
uses a separate `project-cache-probe=` export for disposable files which
remain unchanged while open. The probe rejects writable mounts. It gives
regular files a two-second name lease under normal capacity and keeps
directory and attribute leases at zero. The worker rechecks the path under
the pinned root before OPEN and when reading closed-file attributes.

The worker owns one kqueue and at most 128 vnode watches per cache probe.
On OPEN it drains notifications and checks node ID, size, ctime and mtime.
Only an unchanged watched descriptor gets FOPEN_KEEP_CACHE. A changed
file opens without that flag to discard its guest pages. A replaced name
returns ESTALE for revalidation. Descriptor reuse clears the slot and
reset clears all stamps. Watch failure falls back to direct I/O. An event
does not invalidate pages through an already-open descriptor. Do not select
this probe for live project workloads.

The parity volume profile sets the buffered mount's [readahead window](BENCHMARKS.md#first-buffered-read)
to 512 KiB. PID 1 finds the VirtioFS backing device by mount device number,
temporarily mounts sysfs and verifies the setting before starting a container.
Zero readahead from a direct export stays zero. Other build profiles keep
the kernel's negotiated window unless explicitly configured.

## Worker scheduling

Project sessions use the [lookup polling policy](BENCHMARKS.md#live-project-worker).
It applies to the shared worker, including staging requests in the same VM.
The worker checks for another submission up to 2,048 times after LOOKUP
and the next seven requests. Another LOOKUP renews the budget. A miss
ends the burst immediately. No polling runs between bursts. Sessions
without a project keep their previous scheduling policy.

Use `-Dtree-spin=0` for the parked control. For separate diagnostic runs
add `-Dtree-handoff=true`. The handoff report includes staging and project
traffic. The visibility line counts project operations only. Both reports
are read after the worker joins.

## First latency measurement

Docker CLI 29.10.2, ReleaseSafe, Linux 6.12.121-wisp, Alpine image
`sha256:ca854714302d4ae20c984954864dd1e314230ddbf2164d78300429d975f9c306`.
The script in `src/wick/harness/project_test.py` transforms 64 small text inputs,
then changes one input per round. Each pass checks all content, regenerates
one output and compares the result with a clean host reference. Both paths
keep outputs in guest /tmp. Twenty warm rounds alternate order within one
VM. Elapsed time includes the Docker exec invocation and excludes the edit.

| Input location | Median ms | p95 ms |
| --- | ---: | ---: |
| Live project | 25.37 | 26.14 |
| Guest /tmp | 15.44 | 16.04 |

This synthetic workload measures end-to-end cost. Keep the raw samples
printed by the probe for subsequent comparisons.

## Git status and incremental C builds

Use the trusted Linux ARM64 Git 2.43.0 executable, libpcre2-8.so.0 and
libz.so.1 from the [Git baseline](HISTORY.md#8a-git-baseline-measured-on-apple-silicon).
The probe copies only named tool files into a disposable read-only project
and runs them from guest /tmp. Reproduce the tested runtime on macOS with
the following commands after setting `git_tools` to the baseline directory
and creating `work` and `stage` as above.

```sh
(
  set -eu
  mkdir "$work/tools"
  cp "$git_tools"/{git,libpcre2-8.so.0,libz.so.1} "$work/tools/"
  cd "$work"
  curl -fsSL 'https://deb.debian.org/debian/pool/main/t/tcc/tcc_0.9.27+git20200814.62c30a4a-1_arm64.deb' -o tcc.deb
  curl -fsSL 'https://deb.debian.org/debian/pool/main/g/glibc/libc6_2.41-12+deb13u5_arm64.deb' -o lib.deb
  shasum -a 256 -c <<'HASHES'
12827b480d2976979ee4b69d93f02351ebcc288a22c961d76e84f888e4d4567b  tcc.deb
0966fc3da1a26cc57647c68b5736f791b6e7eb498173a7993f63b6c89b4ed4f5  lib.deb
HASHES
  tar xf tcc.deb data.tar.xz
  tar xf data.tar.xz ./usr/bin/tcc
  cp usr/bin/tcc tools/
  tar xf lib.deb data.tar.xz
  tar xf data.tar.xz ./usr/lib/aarch64-linux-gnu/{ld-linux-aarch64.so.1,libc.so.6,libdl.so.2,libm.so.6,libpthread.so.0}
  cp usr/lib/aarch64-linux-gnu/*.so.* tools/
)
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel/Image --project-dev "$work/tools"
```

Git checks 128 files in eight directories. Each porcelain v1 result must
match both native Git and the expected byte sequence, including the staged
rename, deletion, same-size modification and untracked file. The direct
case uses the host index. The private case seeds a Linux index once per
state, since a host staging operation changes the source index. The probe
also checks in-place edits and atomic replacement with restored mtime
against the already refreshed index. Optional index writes are disabled
during measurement. Wick never rewrites an application's Git settings.

TinyCC 0.9.27 builds nine independent C translation units. The driver
compares contents and recompiles one changed unit per iteration, alternating
atomic saves with timestamp-preserving edits. Both variants link and run
the executable on guest tmpfs. Every object hash, executable hash and exit
code must match a fresh build from a separate guest-local reference.

### ReleaseSafe results

Same Alpine digest, guest kernel and Docker CLI as the synthetic run above.
One warmup followed by [20 timed rounds](project-samples.csv) per case.
All times include Docker exec, in milliseconds. Each Git index seed and
refresh took one additional invocation (64.59 ms clean, 62.73 ms dirty).

| Workload | Live median / p95 | Live with private index | Guest tmpfs |
| --- | ---: | ---: | ---: |
| Clean status | 62.71 / 63.82 | 41.05 / 43.57 | 15.68 / 16.08 |
| Dirty status | 63.50 / 64.52 | 42.05 / 43.69 | 15.59 / 16.26 |
| Incremental C | 20.52 / 21.59 | — | 18.79 / 19.22 |

The original VM clock started in 1970. With stable project stat identity
and change times but before seeding the clock, clean status using the
private index took 62.52 ms median. After seeding it, the full probe
issued 235,636 filesystem submissions versus 295,597 in the earlier run.
These totals include tool setup and all workloads. The index experiment
does not handle automatic reconciliation with host staging. Keep it opt-in
until a correct reconciliation strategy has been measured.
