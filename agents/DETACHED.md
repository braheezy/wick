# Detached Wick lifecycle

Use Apple Silicon, the [pinned kernel](KERNEL.md) and the stock Docker CLI.
The probe directs Docker at a private Wick socket and creates a temporary
store. Only the Alpine variant needs Docker Hub access.

```sh
work=$(mktemp -d)
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --detached
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --detached-pull
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --detached-limits
```

- `--detached` checks a local service, concurrent wait, immediate stop, removal,
  name reuse and an independent exit code of 9.
- `--detached-pull` runs Alpine with a TERM trap. The test checks running and
  exited state, both output streams, the final shutdown line, exit zero and
  SIGKILL on a second container.
- `--detached-limits` checks rejection of port publishing, drains 256 KiB of
  stdout, verifies the first 4096 bytes and kills an auto-removed service.

## Docker Hub image compatibility

The [image check](../src/wick/harness/image_compat.py) uses Docker CLI 29.10.2, two
streaming slots, two vCPUs, 8 GiB and a new store. The offline first
command checks nonblocking getrandom, PID 1, readable /proc/self/smaps
and absence of /proc/sys. Then pull each public tag and run its supplied
entrypoint. The extra loopback checks use a shell entrypoint and private
temporary files under UID 65534. Raw results stay outside the repository.

```sh
work=$(mktemp -d /private/tmp/wick-images.XXXXXXXX)
mkdir "$work/stage"
zig build wick-cli -Dwick=true -Dtree=true -Dwick-parity=true \
  -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  zig-out/kernel-stream/Image --image-compat "$work/images.jsonl"
```

| Docker Hub tag | ARM64 manifest prefix | Verified behavior |
| --- | --- | --- |
| nginx:alpine | a8fb18930226 | nginx 1.31.11, HTTP response on guest loopback with writable paths and port 8080 |
| networkstatic/iperf3:latest | ca9a67845f80 | iperf3 3.22.1, 1 MiB TCP transfer inside the container |
| redis:alpine | 7477cffdefe5 | Redis 8.12.2, PING, SET, GET and clean shutdown with persistence disabled |
| postgres:alpine | 0a6a3fe9e27c | postgres 19.0 version command only |
| node:alpine | 594ed0eb08e2 | JavaScript reports arm64 and computes 42 |
| python:slim | e0bb59531389 | Python reports aarch64 and computes 42 |

These tags can move. The harness prints the resolved manifest digests.
The stock nginx service still fails on its default cache directory under
the fixed UID. Database initialization and durable writes were outside
this check. No image-specific privileges or Redis safety overrides apply.

Docker Hub references allow an optional `docker.io/` prefix and one
namespace. Official names normalize to the old cache key. A namespaced
reference uses `ref-namespace+repository@tag` and retains existing
`ref-namespace@repository@tag` keys. See [image management](IMAGES.md)
for SHA-256 selectors and case-sensitive tags.
The bearer, registry URL and conditional index lookup all use the same
repository identity. Other registries, private credentials, arbitrary
nested names remain unsupported.

Registry pulls stream up to 32 layers independently. Feed zlib at most
128 KiB per input window and count output bytes independently. Gzip ISIZE
wraps modulo 2^32 (RFC 1952 §2.3.1). Check stream termination, trailer
and diff ID before publishing the archive.
The guest accepts ordinary zero-size USTAR hard links to existing regular
files, including a single PAX `linkpath` override up to 1024 bytes. Both paths
must remain inside the extraction root. Reject symlink targets, traversal,
forward links and other extended hard-link headers.

## Image base lifetime

Serial `serve` keeps one image. A pool of N services caches up to N
distinct image manifests. All slots referencing the same manifest share
one verified host archive and one extracted guest lower.
The host resolves the tag on each create. It checks the manifest and
config digests and sends new arguments, limits, mounts and service name
in each launch record. A miss verifies compressed layers and uncompressed
diff IDs before committing a read-only archive in the private stage.

Managed Wick creates a sparse ext4 root disk at each engine start. Its
default capacity is 32 GiB. Use `wick engine config --root-disk 64G` to
change the next boot (1–128 GiB). This disk holds the extracted lower
directories and each container's writable upper and work directories.
Linux can reclaim cached file pages under pressure. The compressed store,
unpacked host stage and sparse guest disk all consume host disk space.
Allow room for all three. Capacity is shared across images, writable
roots and filesystem metadata. There is no per-container disk quota.

The [formatter](../src/wick/runtime/disk.zig) unlinks a new private file
before formatting it. Its descriptor outlives both block workers and
closes after VM stop. A crash releases the file. The guest distinguishes
the new device from the persistent named-volume disk using the Wick root
disk v1 header in ext4's reserved boot area (ASCII `WICKROOT1` followed by
root capacity and persistent volume target in GiB, each a u8). Duplicate or missing identifiers on a two-device
boot fail before mounting either disk. The persistent disk stays separate.

The managed engine locks `volumes.ext4` for the session. Its 128 GiB sparse
logical capacity lets Linux grow the mounted filesystem without replacing
the block device. The guest uses EXT4_IOC_RESIZE_FS at boot or on a
serialized `1 V G <GiB>` request. Never shrink or reformat a prior disk.
Older runtime versions that enforce the 8 GiB backing file limit cannot
open this disk after upgrade. The file descriptor outlives the server and
block worker. Virtio discard sends one validated range at a time to macOS
F_PUNCHHOLE. Allocation also includes ext4 metadata and journal activity.

Named volume inventory and prune operations stay under
`/image/cache/wick-volumes`. Guest-local bind sources use the sibling
`wick-binds` tree. Only the selected subtree crosses into a container.
Each lookup pins a single component without following symlinks and only
directories and regular files qualify. Monitor sources still require their
dedicated grants. A denied host path cannot fall back to guest storage.

The managed [archive budget](../src/wick/container/launch.zig) tracks disk
capacity. Launch files begin with `WICKIMG2` and a settings record.
Each settings or tar record starts with a little-endian u64 payload length
in bytes, excluding the prefix. Prepared archives use the same tar records.
Only staging changes format. Stored OCI blobs remain unchanged.
The small non-managed probes retain their tmpfs budgets.
The launch record carries a separate
zero-based base index. Created, running and exited containers pin the
referenced entry until removal. The lifecycle worker derives pins from
the occupied slots, fills unused entries first and evicts idle entries
in round-robin order. A changed tag can coexist with its pinned old digest.
Failed preparation leaves the previous archive intact. The pool removes
all archives at shutdown. Use a fresh empty stage after a crash.

The pool accepts up to eight concurrent preparation requests. The lifecycle
worker reserves each name, service slot, cache entry and client descriptor
before spawning a thread. Each distinct digest gets one writer with a
private request buffer and cache record. A second client for the same
digest waits for that writer. Until join, lookup skips the previous digest
of any entry being replaced. This prevents a launch from opening a new
archive using the previous manifest.

One kqueue completion wakes the lifecycle worker per writer. After join it
publishes the result and revalidates each reserved create independently.
The lifecycle worker still owns all container state, port and network
checks, volume inventory and start commands. Shutdown joins writers and
releases their waiting clients without creating new containers.
Mount-bearing creates and workspace scans require exclusive admission.
Pulls and volume mutations may receive 409 during preparation. Existing
services can exec, stop and report exits.

The pooled engine runs up to eight concurrent registry pulls. Each worker
has a separate anonymous registry cache. Authenticated state stays request-local.
Pending pulls and uploads share a bounded FIFO with two reader slots reserved
for lifecycle requests. Archive transfers and pruning retain exclusive access.
Serial `serve` preparation still runs synchronously.

PID 1 sets up a lower directory per cache entry. Launchers take an exclusive
flock on the entry's directory through marker inspection and publication.
The extractor inherits the lock so another launcher cannot rebuild the tree
while extraction is in flight. On a manifest change the launcher
invalidates the old marker, verifies the archive's diff IDs and applies
whiteouts in a child chroot. Only a complete extraction gets a ready marker.
A fresh slot gets a private upper and work directory on the root disk.
Retained roots survive stop and restart via detached mounts. Removal drops
the last mount and deletes the writable directory. Slot reuse retries
cleanup before exposing the new upper. Cached lowers remain until slot
replacement or VM shutdown. Named volumes and project grants stay separate.

For a comparison, pass `root=tmpfs` immediately after `serve` or `pair`
before any disk, project or store arguments. This rechecks and extracts
the prepared archive for each launch. See [benchmarks](BENCHMARKS.md)
for the first-write tradeoff.

## Sustained sessions

Run the signed Linux host with `serve` before the storage arguments. Use a
private, empty staging directory separate from the image store.

```sh
work=$(mktemp -d)
mkdir "$work/stage" "$work/store"
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel/Image serve "store=$work/store"
```

In another shell export the printed `DOCKER_HOST`. Run foreground commands
with `--rm`, or use `docker run -d`, stop and remove the service, and
reuse the name. Reuse the same store across sessions to keep images.
[IPv4 networking](NETWORK.md) and [persistent volumes](VOLUMES.md)
remain optional. Add `volumes=/absolute/path/to/data.ext4` between
`serve` and `store=...` for a volume-enabled build.

Use Ctrl-C, send SIGTERM to the signed host or request shutdown over its
private socket. HTTP 202 acknowledges the request. Wait for the host to
finish before reusing the disk.

```sh
curl --unix-socket "${DOCKER_HOST#unix://}" -X POST http://localhost/wick/shutdown
```

The worker watches a Darwin signal queue alongside client and guest events.
It stops accepting new work, gives a running detached service one second
after TERM before KILL unless a stop is already in progress, and waits for
guest completion. A final exec inspection has up to one second after stream
closure. A foreground run, image pull or staging operation already in
progress can delay shutdown. The guest powers off and the host releases
the VM, private socket and staged files. A hung guest can still require
manual intervention.

Use the `wick-cli` command above with these test modes in place of
`--detached`.

- `--serve` runs 21 mixed starts, crosses the 255-command exec serial
  boundary, verifies stale IDs, then sends SIGTERM with an active exec.
- `--serve-pull` repeats the 21 starts on Alpine and uses the HTTP shutdown
  path. Both checks also remove an unstarted container by short ID.
- `--serve-idle` checks a 16-second idle interval, then interrupts an
  incomplete HTTP request with SIGINT.

## Ownership and limits

In `serve`, one container occupies the session at a time. The default probe retains
its two-start limit, 120-second alarm and 15-second listener timeout.
`serve` waits indefinitely for clients and removes the probe lifetime
budgets. Accepted clients still have a 15-second read inactivity timeout.
A successful start acknowledges dispatch. Inspect and wait report
subsequent failures. State and logs live in memory until removal or teardown.

Each sustained create gets a 256-bit Docker ID. Pooled IDs use 240 random
bits and a 16-bit routing hint. The worker verifies the full identity before
dispatch, including the random portion carried in exec IDs. Wick accepts the
full ID, its 12-character prefix and the assigned name. Names shaped
like either ID are reserved. The single outstanding console exchange
reuses digits 1–9 after exit. Network queues use a separate 64-bit
generation so an old packet cannot match a reused console digit.

The session worker owns the Docker connections and retained state. During a
detached run it blocks on the listener, guest notifications and cancellation.
It parses one client request at a time. Each container can hold eight
waiters and one lifecycle request. A removal waiter stays registered
across process exits and restarts until the slot is released. The VM owner alone
writes console commands. Shutdown interrupts the worker before releasing its
sockets and staged image.

Wick control v1 uses DET with a single run ID. The guest monitors the child,
its two pipes and the control console. Each retained output frame carries up
to 12 bytes as hex and waits for an acknowledgement. On this console
transport the guest sends the first 4 KiB across both streams and drains
additional bytes locally. PIPE uses the shared window described below.
A stop may cross an acknowledgement or natural exit. The run ID keeps a
late signal from targeting a subsequent child. Stop accepts 0 through 30
seconds, defaults to 10 and escalates to KILL at the deadline. The initial
signal comes from the stop or restart request, container configuration,
image configuration or SIGTERM, in that order. Zero
and plain kill send KILL immediately. Stop completes after observed exit.

Docker Engine API v1.52 support here covers full IDs and simple names,
unfiltered ps and ps -a, selected inspect fields, logs, wait, stop,
kill, pause, unpause, start after exit, restart, removal after exit and forced removal of running detached containers.
`docker rm -f` sends KILL and completes after reaping. Restart persistence remains outside this workflow. See [networking](NETWORK.md) for the opt-in localhost publishing checks.

### Docker logs

Docker Engine API v1.52 ContainerLogs supports stdout and stderr selection,
`--tail N`, `--tail all`, `--since`, `--until`, `--timestamps`, and `--follow`.
The CLI converts durations and dates to Unix seconds with optional fractional
nanoseconds. The API uses that decimal form. Both Wick logs command spellings
forward `--details` and `--details=true` as `details=1`. Explicit false disables
it. Wick has no configured logging attributes to add, so logs remain unchanged.

Engine v1.52 `HostConfig.LogConfig` accepts `json-file`, `local` and
`none`. Inspect preserves the driver and supplied `max-size`, `max-file`,
`mode` and `compress` strings. The two history drivers support explicit
blocking delivery and disabled compression. Rotation uses fixed-size payload segments within the
session history. The default `json-file` has no additional rotation limit
and uses one segment when a size is set. The `local` defaults are five
20 MiB segments, subject to the much smaller history ceiling. The `none`
driver skips history allocation and returns HTTP 501 for log reads.
Native foreground followers use `wick_live=1` with follow enabled for
live delivery without replay on such services.

- PIPE mode retains the most recent 64 KiB or 4,096 transfer fragments per
  service, whichever fills first. Storage is allocated on first output.
  Eviction may leave a partial first line. The stock console transport retains
  its original first 4 KiB budget, including live delivery. Use the
  [streaming kernel](#streaming-and-terminals) for sustained logs.
- Wick timestamps a line at host receipt of its first retained fragment.
  Times are UTC with nine fractional digits. The interval includes the
  start and excludes the end. Tail counts selected lines across both
  streams before time filtering. A trailing unterminated line counts.
  TTY output is a single raw stream.
- Replay and registration happen in the same session-worker turn.
  `--tail 0 -f` starts with the next write. A follow request on an exited
  service returns its snapshot and EOF. Manual restart of a running service
  keeps the history and followers. Automatic retry closes process streams
  and preserves history so Compose can follow from the next start event.
  Final exit closes followers, and removal frees history.
- Up to four clients can follow each service, with 32 total across a pool.
  Nonblocking sends disconnect a stalled follower when its socket fills.
  Subscriber admission reclaims disconnected readers even on silent
  services. Timed follows wake the event loop for expiry without waiting
  for further guest output. Untimed follows need no timer.

The `--serve-pull`, `--pair` and `--streams` probes use the stock Docker CLI
to check replay, split lines, binary output, time filters and following.
The streaming probe also tests eviction, TTY merging, follower capacity,
cancelled clients and a 4 MiB producer with stalled readers.

### Running container lifecycle

Wick v1 sends `1 L <slot> <code>` and waits for `1 l <slot> +` or
`1 l <slot> !` before completing the Docker request. The guest waits for
the usual ACK. Only one lifecycle request can be outstanding per slot.
The client can disconnect without cancelling an accepted command.
For a non-default stop signal, append `:<signal number>` to the seconds in
`1 K <slot> <seconds>` or to the restart code in `1 L <slot> <code>`.
The session queues the command and signal as one atomic value.

- Codes 1 through 31 follow the Linux arm64 signal table. Docker kill accepts
  decimal numbers or case-insensitive names with an optional SIG prefix.
  KILL uses the existing stop path and waits for exit. Other signals go to
  the container init process. Linux PID 1 signal handling rules apply.
- Codes 32 and 33 freeze and thaw the whole service cgroup. PID 1 checks
  `cgroup.events` for up to one second while servicing other slots.
  Inspect reports both running and paused. New execs conflict until thaw.
  Stop and forced removal thaw the group first.
- Codes 64 through 94 restart with a 0–30 second grace period. A trusted
  guest helper enters the mount namespace via pidfd and uses nonrecursive
  `open_tree` to retain the root. After reap and cgroup cleanup, the next
  launcher uses `move_mount` and rebuilds private mounts and process state.
  ID, writable root, log budget, waiters and exec sequence span the restart.
  A failed root capture leaves the original service running.

Manual restart covers running detached services with no active exec,
stats request or pending refresh. In a pool, the guest reports the old
process exit with `1 l SLOT -CODE` before launching its replacement. The
host closes the previous attachment and completes process waiters. A
successful setup acknowledgement publishes start and restart events
without increasing the automatic retry count. Pool services with live project binds retain the
grant and reopen the selected sources. Serial project binds, synchronized
workspaces, serial NAT sessions and paused containers reject running restart.

For Engine v1.52 ContainerStart and ContainerRestart after exit, a pooled
container keeps its writable filesystem within the current VM session.
Auto-remove containers, PID joiners and non-shared project workspaces are
excluded. Each retained slot holds one nonrecursive root mount, the launch
record and staged inputs until removal or shutdown. Child mounts are set
up again on start. Treat tmpfs contents as transient. The old process and
its cgroup are gone and published ports must be reacquired. A port conflict
leaves the stopped container available for another attempt.

Wick pool v1 appends `R` to the final exit status (after any `!`) when
PID 1 retains the root. `1 U <slot> <stream-mode> <published>` consumes
that record to launch the original command with the same identity and log
budget. `1 D <slot>` releases it before another launch can reuse the slot.
Both commands use the usual bank and newline framing.

For root retention and [automatic restart](COMPOSE.md#restart-policies) the guest launcher sends
a one-byte `!` on the private setup socket. PID 1 retains the root before
acknowledging with `+`, so even a short-lived command can be retried.
The pool releases child resources after reap and uses the existing poll
deadline for backoff. Wick pool v1 sends `1 P <slot> <exit-code>` when it
schedules a retry and `1 P <slot> +` on successful relaunch, each with the
usual slot ACK. Only a final exit sends `1 X`. Shutdown cancels retries.
Container state does not survive VM loss.

The `--pair` probe exercises
signals, paused state, peer progress, graceful and immediate restarts,
writable file retention, read-only remount and fresh private tmpfs.
The `--serve` probe exercises serial restart and exec after replacement.

## Attached runs in a service pool

`docker run --rm --network none alpine true` can run concurrently up to
the configured pool capacity. Docker Engine API v1.52 ContainerAttach
accepts `stream=1` with `stdout=1`, `stderr=1` or both before start.
Each slot owns one upgraded connection and separate wait connections.
With the stock kernel the worker forwards at most 4 KiB across both
streams. An exit frame ending in `!` marks overflow. Wick reports 125
to a still-attached run. Detached services keep their original exit code.

### Streaming and terminals

Build the [UIO kernel](KERNEL.md) with `zig build kernel-stream` and pass
`zig-out/kernel-stream/Image` to the same `pair` or `slots=N` invocation.
The pool negotiates streaming at boot. The serial session and workspace
transports using PAGE or SYNC keep their original protocols. The live
Docker CLI check uses a disposable VM and pulls Alpine.

```sh
stage=$(mktemp -d /private/tmp/wick-stream.XXXXXXXX)
zig build wick-cli -Dwick=true -Dtree=true -Dwick-parity=true \
  -Dfs-root="$stage" -Doptimize=ReleaseSafe -- zig-out/kernel-stream/Image --streams
```

Engine v1.52 ContainerAttach with `stdin=1` connects the upgraded socket
to guest fd 0. A socket half-close sends EOF after the queued bytes.
Stdout and stderr retain Docker multiplex headers. A slow attach reader
applies backpressure to that service. Log followers have separate sockets.
Stop and shutdown can discard a blocked packet. A clean exit with
incomplete delivery reports 125.

For `docker run -it`, PID 1 opens a PTY in a private devpts mount. The
child becomes a session leader and takes the controlling terminal before
dropping privileges. The guest terminal driver handles echo, canonical
input and Ctrl-C. Output is one raw stream. ContainerResize updates
TIOCSWINSZ, and Docker's WINCH request is forwarded. A PTY has no pipe
half-close, so stdin EOF injects a single Ctrl-D. Arbitrary raw terminal
modes need their own exit sequence. Live attachment after start and
interactive exec remain outside this path.

Wick control v1 advertises UIO with `1 HELLO IO`. New guests add ` S` for
[runtime secrets](COMPOSE.md#runtime-secrets). Only PIPE pools advertise
`runtime_secrets` in the Wick Compose snapshot. The engine accepts the
[base64 packet](../src/wick/container/runtime_secrets.zig) in ContainerCreate.WickSecrets.
A secret start appends S after the mode digit (0 for detached without streams).
The VM owner publishes a slot byte, little-endian u16 length and packet in
the last 16 KiB of UIO. The supervisor copies the packet to the service launch mapping,
clears the payload and releases the slot before another packet start. The
mapping lives through exec sessions and is unmapped at service teardown.

Guests supporting [extraction progress](PROGRESS.md) append ` G` after
` S` in HELLO. On a fresh pool start with `X-Wick-Extract: 1`, the engine
replaces the separator before the stream mode with `G`, preserving the
31-byte limit for packets and PID joins. Retained roots use the existing
resume command. The extractor sends up to 33 nonblocking setup packets,
each containing `@` and two 12-digit hexadecimal counts, current then
total. The supervisor forwards these as slot-addressed `g` frames and
sends `g` with `+` when the setup socket closes. Each frame receives the
usual ACK, even if the HTTP reader disconnects.

The [decoder](../src/wick/transport/extraction.zig) checks length, count,
monotonicity and a stable nonzero total on both sides of the control socket.
Only opted-in clients receive HTTP 102 responses carrying the two counts
in `X-Wick-Extract`. The slot holds one start socket until setup ends,
the process exits or the engine shuts down. HTTP 204 still acknowledges
scheduling. Wait, logs and health checks report workload outcomes. Ordinary
Docker starts keep their immediate response.

With `1 HELLO IO S G L`, a PIPE pool can send prepared launch settings
in the same exclusive window. A start carries either `L` for the JSON
settings or `S` for secrets after the mode digit. The host keeps the
packet private from create until start. The VM thread waits for the
previous grant to clear before publishing the next packet. The guest
copies and clears it before spawning the child. Exec and restart use the
saved launch record. Image verification, extraction, isolation and
cleanup still run as usual.

A launch with secrets, more than 14 KiB of settings, inline image layers
or no negotiated launch window keeps its atomic `WICKIMG2` file. Both
paths use the same JSON serialization and 16 KiB settings limit.

For [guest host PID access](COMPOSE.md#guest-host-pid-namespace) the
pool greeting includes the explicit slot count followed by ` H` before LF.
Guest PID 1 reaps orphans with wait4 while its child supervises the pool
and retains exclusive ownership of workload exit statuses. A DET or PUB
start suffix `H` follows the mode digit and optional packet marker
(e.g. `0SH`). Only these starts omit CLONE_NEWPID. Each workload retains
its own mount namespace and cgroup. As for joining services below, drain
the cgroup on exit because Linux leaves surviving descendants running.
See Linux v6.12.121 kernel/pid_namespace.c and kernel/exit.c (forget_original_parent).

In these pools the guest reports each prepared workload's initial-namespace
PID using `1 i <slot> <decimal pid>` with the usual bank byte and ACK.
This precedes manual restart acknowledgement or automatic restart success.
Use the value only for Docker inspect. Lifecycle operations retain pidfds.
Private-only pools keep the original greeting and supervisor path.

For [service PID sharing](COMPOSE.md#service-pid-sharing) the host
appends `P`, one bank byte and one slot byte before the newline, after
the mode digit and optional packet marker. Use mode 0 without streams.
The VM owner checks the full ID at dispatch and sends a self reference
on stale identity so the launcher exits 126. The guest pins the owner's
pidfd for the lifetime of the retained launch record. Linux setns with
CLONE_NEWPID changes the namespace of future children. The single-threaded
supervisor restores its own namespace for children immediately after
clone. A failed join never runs the workload in a fallback namespace.

A joining service has its own cgroup. Watch its pidfd even with open
pipes. On exit, use cgroup.kill for surviving descendants and wait for
cgroup.events to report an empty group before slot reuse. During retry
backoff the owner's pidfd wakes the pool if the namespace disappears.

The host selects
`1 PIPE` only when the reserved region is available to the pool.
A streaming start appends a space and one mode digit to DET or PUB
(1 output, 2 duplex, 3 terminal, 4 interactive terminal, 5 detached logs). PID 1 owns
the first 128 KiB of the [UIO window](NOTES.md) until it sends
`1 B <slot> <kind><length>`. O and E publish output, I requests input
and P retries a blocked write. I and P carry zero length. The VM owner
validates the frame and snapshots output before handing it to the worker.
The worker uses nonblocking sockets and holds at most one unsent packet
per slot. The owner copies input before replying `1 b <slot> <result>`.
A dash means retry, 1 acknowledges output, and input returns a byte
count with zero for EOF. Only one transfer is outstanding across the pool.

The guest copies the window in aligned, volatile 16-byte ARM64 vectors.
The final vector fits in the window, with output padding zeroed before
publication. The declared length limits delivery in both directions.
For small writes from a lone output-only producer, PID 1 allows one extra
150 µs fill interval per packet after at least 8 KiB. Control, DNS and
parked-service events interrupt that wait. Other active services, duplex
input, stderr and terminals bypass the extra interval. On macOS the worker
drains a nonblocking input burst for at most 256 receive attempts. It stops
immediately on an empty socket for a terminal or a burst below 8 KiB, and
allows up to 48 consecutive retries for larger nonterminal bursts.

Resize is `1 W <slot> <hex>` with rows in the high 16 bits and columns in
the low 16 bits. WINCH uses the same signal path as other kill requests.

## Service statistics

Docker CLI v29.10.2 `container stats --all --no-stream` lists running,
created and exited containers. With explicit names, only those targets
are sampled. Stopped containers return identity and zero counters from
the engine without scheduling guest work. Wick's native stats command
uses JSON rendering with Docker CLI v29.10.2 presentation fields
`ID`, `Container` and `Name`. The `ID` field defaults to 12 characters.
`--no-trunc` exposes the full ID, and `--no-trunc=false` restores truncation.
The engine's lowercase `id` and other raw statistics remain available.
The disposable regression is
`python3 -B src/wick/harness/stats_all_test.py zig-out/bin/wick`.
The guest-free wire regression is `stats_all_wire_test.py` in the same directory.

For running pooled services, `docker stats --no-stream NAME...` uses
Engine API v1.52 ContainerStats with `stream=false`. One request per slot
can wait for samples. A second concurrent request or an exit during
sampling returns 409. PID 1 takes two fresh CPU readings at least 100 ms apart, spanning
whole guest scheduling periods rounded up to a millisecond. The default
is 100 ms and the longest interval is one second.
The existing poll loop schedules only pending pairs and services the slots
concurrently. The shorter interval gives less smoothing on bursty work.
The API also accepts `one-shot=true` with `stream=false` for a single
full reading and zero previous CPU counters.

Wick control v1 sends `1 S <slot> <count>` with count 1 or 2. Each
`1 s <slot> <data>` reply carries 24 hex digits in big-endian field order
(48-bit CPU microseconds, 32-bit memory KiB, 16-bit task count) or `!`
on read or range failure. The first reply of a pair reads only cpu.stat
and zeroes the unused memory and PID fields. The final or single reply
reads all three counters. Each reply uses the normal slot ACK. Exit
retires any outstanding request before reuse.

[Stats.zig](../src/wick/engine/Stats.zig) reports CPU time, memory usage and task
counts from `cpu.stat`, `memory.current` and `pids.current`. Aggregate CPU
capacity uses host elapsed time times configured guest vCPUs. Unlimited
memory uses configured guest RAM. Streaming remains unsupported.

Before the final reading, the guest can send up to three additional
acknowledged stats records. The payload starts with M, N or B followed
by 22 unpadded base64 characters encoding two big-endian u64 byte counts.
M carries inactive file cache from `memory.stat` and a reserved zero.
N sums received and transmitted bytes across non-loopback devices in
`/proc/<pid>/net/dev` under one Engine network key, `aggregate`.
Host networking and services borrowing a peer's network skip this
measurement. B sums read and written bytes across `io.stat` devices
when the kernel provides the cgroup I/O controller. Missing or oversized
optional readings are omitted. Docker can display zeros for omitted fields.

## Running commands inside a service

Use the same prerequisites as above. The offline check reads a file written
by the service and verifies binary output, stderr and exit code 9. The live
check pulls Alpine, exercises working directory and environment overrides,
reads back a write from another command and checks UID and PID visibility.

```sh
work=$(mktemp -d)
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --exec
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --exec-pull
```

Docker Engine API v1.52 ExecCreate, ExecStart and ExecInspect support one
command at a time inside a detached service. Attached execution uses both
output streams. Detached Docker and Compose exec create with all attach flags false
and starts with `Detach: true`, receiving HTTP 200 before guest completion.
The guest discards output and retains the usual exit status for inspection.
Managed pools support stdin with `exec -i` and a private pseudo-terminal
with `exec -t` or `exec -it`. Compose privileged exec grants the reviewed
[capability additions](COMPOSE.md#privileged-exec). The command
inherits the image environment and working directory. Use `-e NAME=value`
and `-w /absolute/path` to override them. Exec inherits the resolved service
UID and GID by default.
Use `-u USER[:GROUP]` to override them for a single command. See
[service users](COMPOSE.md#service-users) for account resolution and restrictions.

Wick stages up to 8 KiB of request JSON in a private file with mode 0600.
A run digit and a serial identify the file. Only dispatched commands advance
the serial, which cycles from 1 through 255. Docker exec IDs include a
container-specific prefix and a 64-bit sequence. A new create supersedes
an unstarted request. A running command blocks another create. The newest
256 exec records remain inspectable until container removal.
The host closes the file before signaling the guest and removes it on
completion, container exit or teardown.

A close-on-exec pipe gates startup. A guest launcher uses the service pidfd
to join mount, PID, network, IPC and UTS namespaces, then forks for PID
namespace membership. The child reads settings from the private export
before entering the running container's merged root. The launcher reaps the command
and the guest agent reaps the launcher.

Managed pools exchange exec data through the 128 KiB shared window. The
host retains at most one unsent output packet per exec and the guest polls
the input pipe independently of service attach. Pipe EOF closes only stdin.

Terminal exec stages the request and sends `I` (interactive) or `T` followed
by four hex digits each for rows and columns. ExecResize uses a ten-digit
`W` payload with a two-digit serial prefix so late updates cannot resize the
service or a different active exec. The guest command establishes its own
session and controlling terminal inside the PID namespace. The master
carries combined output, returned as an unframed Docker raw stream.

Run `python3 src/wick/harness/exec_stream_test.py zig-out/bin/wick` for shared
stream, backpressure and log tests. The console-only probe still has a
4096-byte combined output limit and reports 125 on overflow. Missing programs return 127. Closing
Docker leaves the command running without replay. Stop can interrupt the
command. The client sees the observed command status or 125 if the service
exits before the command status arrives. The live check covers these cases.

## Resource limits

Use the [pinned kernel](KERNEL.md) with the three cgroup v2 controllers.
The Wick image probe runs on one vCPU and 256 MiB of RAM. Example stock
CLI invocation after setting `DOCKER_HOST` to Wick's private socket:

```sh
docker run -d --name svc --memory=32m --cpus=0.5 --pids-limit=12 alpine sleep 60
docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{.HostConfig.PidsLimit}}' svc
docker exec svc true
docker stop -t 0 svc
docker rm svc
```

| Docker option | Supported positive values | Guest setting |
| --- | --- | --- |
| `--memory` | at least 6 MiB, up to signed 64-bit bytes | `memory.max` in bytes |
| `--cpus` | 0.01–1, truncated to whole µs per period | `cpu.max` with a 100,000 µs period |
| `--pids-limit` | 1–4096 tasks including threads | `pids.max` |

These ranges are Wick probe policy. Omission or zero leaves the corresponding
controller unlimited within the VM. A PID limit of -1 also means unlimited.
Engine `MemoryReservation` sets cgroup v2 `memory.low` for best-effort
protection starting at 6 MiB, bounded by any hard memory limit.
`CpuShares` from 2 through 262144 maps to `cpu.weight` from 1 through
10000 via opencontainers/cgroups v0.0.6. Zero preserves the defaults.
Engine `CpuPeriod` and `CpuQuota` set the cgroup v2 scheduling window and
budget directly. They cannot be combined with `NanoCpus`. See the
[Compose limits](COMPOSE.md) for CPU, affinity and swap ranges.

`docker container create/run --cgroup-parent` (also `docker create/run`) accepts a
cgroupfs parent in the managed guest. Relative and absolute spellings address
the same hierarchy beneath the guest cgroup root. Inspect preserves the
supplied spelling. An empty value or `/` uses the default root. Parent paths
are limited to 96 bytes and four components of ASCII letters, digits, `-`
and `_`, excluding the reserved `work` and `work-` slot names. The supervisor
creates shared parents and removes them when the last leaf is retired.
Resource limits and exec operations continue to target the individual leaf.
Systemd slice syntax and explicit cgroup namespace selection remain unsupported.
Verify create, run and Compose routing and placement with
`python3 -B src/wick/harness/cgroup_parent_test.py zig-out/bin/wick` and
repeat with `--live` on a signed runtime.

Container create and run accept `--blkio-weight` (unsigned 16-bit value).
The pinned Linux 7.4 kernel profile lacks BFQ and I/O cost scheduling.
A nonzero weight produces a create warning and inspect reports zero,
matching [Moby v25.0.0-rc.2 `daemon/daemon_unix.go`](https://fuchsia.googlesource.com/third_party/github.com/moby/moby/+/refs/tags/v25.0.0-rc.2/daemon/daemon_unix.go) (controller availability
is checked before the normal 10–1000 range). Relative I/O scheduling
remains unavailable with this kernel. Run the disposable image fixture
with the `--blkio-weight` mode of `wick-cli` to verify create and cleanup.

PID 1 mounts cgroup v2 outside the container root. Each pooled service and
each limited serial workload gets a fresh group. The launcher joins after extraction and before dropping
privileges. Staging memory and existing tmpfs image pages remain outside the
workload budget. Exec uses Linux `clone3(CLONE_INTO_CGROUP)` so even the first
task of an exec must fit. At a full PID limit, exec returns 126. The privileged
launcher stays outside the group to reap the child. PID 1 removes the group
before reporting exit, including after setup failures. The serial probe
treats failed cleanup as a guest failure.

Run these checks from the repository root with Docker CLI 29.10.2. Only
the last needs registry access.

```sh
work=$(mktemp -d)
for mode in --resources-run --resources-failure --resources --resources-pull
do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- \
    zig-out/kernel/Image "$mode" || exit 1
done
```

The foreground checks fault in 48 MiB with and without a 16 MiB limit
and start a second container after a missing executable. The detached
fixture checks CPU throttling, rejection of excess forks and execs, and
service survival after an exec's memory exhaustion. Alpine repeats the
memory and exec checks. The [volume service](VOLUMES.md) exercises budgets
together with network publication, data persistence and clean restart.

## Image process policy

Each image gets a read-only, nosuid, nodev, noexec proc mount in its
PID and mount namespaces. The launcher keeps process entries, kernel
symlinks (including /proc/mounts), stat, cpuinfo, meminfo, uptime and
loadavg. Other global files and directories are covered with empty
read-only mounts before the entrypoint runs. The /sys view includes
only the CPU subtree. These counters describe the Linux VM and may
include other workloads. They do not describe macOS or enforce container
resource limits. Mount targets at or below /proc are reserved. Redis uses [its ARM64 copy-on-write check](https://github.com/redis/redis/blob/unstable/src/syscheck.c)
to read /proc/self/smaps. Isolated network namespaces bring up loopback
without an external interface.

The [guest launcher](../src/wick/guest/isolation.zig) resets capability sets,
replaces inherited groups with explicit nonzero group grants, switches to the
[resolved IDs](COMPOSE.md#service-users), sets `no_new_privs` and installs
the syscall filter. The default capability sets are empty.

A managed image with no configured user can start as UID 0 in
a private PID namespace when every mount is a named or anonymous volume
or a VM-local or live VirtioFS bind. An empty mount list also qualifies. This requires
no runtime secrets, no `ALL` capability drop and either the original
`ENTRYPOINT` or, for images without one, the original `CMD`. Replacing
the entrypoint or overriding a CMD-only image's command disables the grant.
Without explicit additions the bounding, permitted and effective sets are limited to CHOWN, DAC_OVERRIDE,
FOWNER, KILL, SETGID, SETUID, SETPCAP and SETFCAP. The startup filter
allows setxattr and fsetxattr so libcap can write file capabilities on
guest storage. Linux still enforces no_new_privs on exec. With any live bind, Wick
removes SETFCAP and the corresponding extended attribute syscalls. The
Mac export still enforces its path and write grants and denies ownership
changes. A writable bind allows the entrypoint to modify exported files
with the Mac engine user's access. Monitor mounts and replica, disk and
writeback workspaces exclude the entire startup grant. These rights allow initializing private
files, supervising children, switching accounts and reducing the bounding
set with tools such as setpriv. SETPCAP also permits changing securebits
and adding bounded capabilities to the inheritable set. The entrypoint can stay root
and can run user-supplied commands with these rights. Exec inherits the
service identity by default. Explicit exec user overrides get no capabilities.
Use `--cap-drop=ALL` or an explicit nonzero user to disable this behavior.

Managed image containers with private PID namespaces can request
`--cap-add` repeatedly. The [allowlist](../src/wick/container/capabilities.zig)
accepts NET_ADMIN, NET_BIND_SERVICE, SYS_NICE and SYS_TIME, case-insensitively,
with an optional CAP_ prefix. `--cap-drop ALL` removes the automatic image
init grant. The explicit additions still apply. Named drops in Compose
or Engine `HostConfig.CapDrop` subtract from the initialization mask before
the guest selects its syscall filter. The guest always clears the upper
capability word. A named drop never grants a capability or enables a
syscall. The engine validates the
names and the guest validates the mask again. Wick carries the additions
through execve for non-root processes using the inheritable and ambient
sets. This applies to a configured non-root image user as well. Default
exec inherits the service policy. Explicit exec user overrides get no grants.

The existing seccomp policy still applies. NET_ADMIN allows private
interface operations and NETLINK_ROUTE queries. The stream kernel rejects
non-GET rtnetlink requests from tasks with no_new_privs. Wick checks the
guard before launching processes with NET_ADMIN and blocks legacy route
write ioctls with seccomp. SYS_NICE enables setpriority for the caller only.
SYS_TIME is visible in the capability sets but cannot change the shared
VM wall clock. Linux time namespaces do not isolate CLOCK_REALTIME.
Clock adjustment, time setting and real-time scheduling calls stay blocked.
No capability implies privileged mode, a writable /proc or a device grant.

Run `python3 -B src/wick/harness/capabilities_test.py /opt/homebrew/bin/wick`
for disposable guest checks, including stock Docker when installed.

Each service defaults to a private IPC namespace. Exec and probes join
the selected namespace. For [Compose IPC sharing](COMPOSE.md#service-ipc-sharing),
the supervisor stages a bounded tmpfs per shareable slot. Pool start
suffix `I<bank><slot>` selects a target by pinned container identity.
For the target, three printable bytes encode the page count minus one
using two, six and six bits. The child joins only the target's IPC
namespace with a pidfd, clones the selected mount with `open_tree`,
detaches the staging directory and installs the clone at `/dev/shm`
after entering the image. The supervisor releases the staging mount
when it discards the target launch record.
The filter permits System V shared memory and semaphore operations, account
changes subject to Linux credential checks, and FIFO creation through
`mknodat`. Linux checks `capset` against the task's credentials and bounding
set. Device creation and namespace changes remain blocked.
Thread affinity changes via `sched_setaffinity` require PID zero (calling
thread), including when the PID namespace is shared.
The launcher defaults to a private 64 MiB tmpfs at `/dev/shm` with nodev, nosuid
and noexec. A fresh writable named volume for image initialization inherits
the image directory's mode and IDs when both directories are empty.
An explicit service user can also inherit this metadata when the image
directory belongs to its resolved UID. Only default, empty writable volumes
qualify, including ones left empty by an earlier failed startup.

A setup error prevents execution. PID 1 and privileged setup helpers remain
outside the filter.

Wick generates a classic BPF program at compile time from the pinned Zig
ARM64 syscall enum. It checks the syscall ABI first. The allowlist covers
ordinary file, memory, process, signal, timing and networking operations.
Unlisted calls return `EPERM`. Ordinary forks and threads use legacy
`clone` with namespace and tracing flags restricted. Image calls to
`clone3` return `ENOSYS` to permit libc fallback. The exec launcher can
still place children directly in a [limited cgroup](#resource-limits)
before installing the filter. See the [Linux 6.12 seccomp documentation](https://docs.kernel.org/6.12/userspace-api/seccomp_filter.html)
and [Linux capability sets](https://man7.org/linux/man-pages/man7/capabilities.7.html).

The launcher sets both `RLIMIT_NOFILE` values to 1,048,576 for image
commands and exec before dropping capabilities. The guest supervisor
retains a separate descriptor budget. The filter allows the six native
Linux AIO calls used by libaio and denies the three io_uring calls.
MariaDB 11.8 can report the io_uring denial and use native AIO.

Run `python3 -B src/wick/harness/image_entrypoints_test.py /path/to/docker.sock`
against a disposable managed VM with the Docker CLI. It uses WordPress
and MariaDB without restart policies, checks the first copy and retained
permissions, and queries MariaDB for native AIO, open files and table cache
capacity. It also checks Gitea supervision, PostgreSQL checkpoints and
restart persistence, and explicit capability drops. It publishes no ports and removes its temporary database volume.

By default, detached processes and noninteractive exec commands inherit a readable
`/dev/null` on descriptor 0 when no input stream is attached. Programs
can check whether stdin is a terminal and receive immediate EOF on read.
For `OpenStdin` without an attached input client, PIPE modes 6 (logs)
and 7 (attached output) let PID 1 retain the pipe writer until child
cleanup. A late input attachment activates forwarding on demand. When
the client disconnects, the writer stays open for the next attachment.
Attached pipes and terminals keep their normal input streams.

Docker inspection reports the configured user, capability additions, drops and no-new-privileges
setting. The [create policy](../src/wick/container/policy.zig) accepts explicit
`--user=65534:65534 --cap-drop=ALL --security-opt=no-new-privileges`.
It rejects privileged mode, unlisted capabilities, host IPC/UTS sharing,
custom seccomp profiles, devices and additional groups. Privileged exec
requires private PID and network namespaces. Exec rejects zero IDs for
host PID mode and PID namespace joiners.

Run the offline checks on the pinned kernel with the stock Docker CLI.

```sh
work=$(mktemp -d)
for mode in --policy-run --root-run --policy
do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- \
    zig-out/kernel/Image "$mode" || exit 1
done
```

The fixture reads kernel state after execve and checks the responses to
`unshare(0)` and `clone3`. The detached check also verifies rejection before
staging, inspection, service reuse and denial of privileged fixture exec.
The pure tests evaluate the generated instructions against ARM64 and
mismatched ABI inputs without hypervisor access.

Use trusted images. This profile targets the verified probe workflows.
Programs needing other syscalls may fail. The kernel lacks user namespaces,
Wick shares the guest cgroup namespace, and online services use the VM's
network namespace. The policy does not cover the legacy benchmark fixtures.

### Read-only roots and private temporary files

Docker Engine v1.52 ContainerCreate accepts `HostConfig.ReadonlyRootfs`
and the plain `HostConfig.Tmpfs` entry for `/tmp`. ContainerInspect reports
both. The guest prepares the container root and its child mounts, then uses
a read-only bind remount on the private root before dropping privileges.
An exec child enters the same mount namespace. A writable named volume or
project bind keeps its independent grant. Image roots remain writable by
default. No privileges or UID changes are required.

```sh
docker run --rm --read-only --tmpfs /tmp alpine sh -ec 'echo hello >/tmp/example && cat /tmp/example'
```

Wick limits this scratch mount to 16 MiB and 4,096 inodes with mode 1777,
nodev, nosuid and noexec. The launcher checks that the mountpoint is a
directory without following symlinks. The mount disappears with the
namespace. Other destinations, custom options, `--mount type=tmpfs`
and conflicting mounts at or below `/tmp` are unsupported.

The offline `--root-run` probe checks EROFS in a mode-0777 directory and
then verifies writable defaults on the next launch. The `--policy` probe
checks inspect and exec in both modes. Run the [project test](PROJECTS.md#reproduce-on-apple-silicon)
for Alpine scratch isolation, denied options and independent project access.
The [offline volume test](VOLUMES.md#run-the-stock-cli-checks) writes from
an exec child through a separate persistent mount.

### Image wall time and devices

Wick v1 image starts (IMG, DET, PUB, NAT and LOS) carry host Unix time in
nanoseconds as a space and 16 hexadecimal digits after the run ID. The
25-byte line fits the 32-byte console frame. PID 1 seeds CLOCK_REALTIME
before starting the first image. Later starts leave the running clock alone.
This gives guest-local outputs a time base comparable to live source edits.
It provides no continuous synchronization or correction after host sleep.
The decoder still accepts the original eight-byte request.

After layer extraction, the launcher mounts a private 64 KiB tmpfs at
/dev with execution and setuid disabled. It creates null, zero, random,
urandom and tty, plus fd, stdin, stdout and stderr links into /proc/self/fd.
Before dropping privileges, the launcher assigns the anonymous output
pipes to the selected UID and GID. This lets servers reopen their log
streams. The image root and project mounts retain NODEV.

## Private service ports and hostnames

As in [Moby v28.5.1](https://github.com/moby/moby/blob/v28.5.1/daemon/oci_linux.go#L707-L724),
the trusted launcher sets `net.ipv4.ip_unprivileged_port_start=0` in
each new network namespace. It uses a temporary proc mount before entering
the image. Shared guest networking skips this step. Applications retain
the read-only PID-only proc view and the image process policy above. Host port
publication remains a separate operation.

The default hostname is the first 12 container ID characters, following
[Moby newContainer](https://github.com/moby/moby/blob/v28.5.1/daemon/container.go#L131-L141).
The Docker API also accepts an explicit DNS hostname up to 64 bytes.
The private UTS name, /etc/hostname, /etc/hosts and inspect agree across
restarts. An explicit HOSTNAME environment value overrides the default
in the process environment. The service alias still controls bridge DNS.
Run `python3 -B src/wick/harness/ephemeral_test.py zig-out/bin/wick` to check
two simultaneous port 80 listeners and a retained-root restart.

## Configurable service pool

Select `slots=N` with a decimal count from 1 through 1000 in the same argument
position as `pair` below.
The capacity is fixed for the lifetime of the VM. `pair` still selects two,
and `serve` keeps the serial foreground and detached paths. All pool sizes
use the same kqueue worker, detached lifecycle, private bridge, and Compose
snapshot API. A created or exited container still occupies a slot until
removal. Preparation reserves its slot until the worker joins. The HTTP worker
allows one partial request per configured slot with a minimum of eight
readers. The preparation queue still admits eight outstanding requests.

[Pool.zig](../src/wick/engine/Pool.zig) allocates extra records once at startup and
keeps their addresses stable. The first record owns the shared listener and
volume inventory. The session joins workers before releasing extra records
and finally closing the listener. The vCPU owner only reads the fixed
capacity and atomic control mailboxes while the lifecycle worker is active.
[slots.zig](../src/wick/transport/slots.zig) defines the bounds, console ID mapping
and compile-time paths. The kqueue worker tracks ready readers and touched
slots in bitsets. Only touched slots publish commands after a request.
Shutdown visits the whole pool. Creation, name and short-ID lookup, DNS,
and inventory can still scan records. The vCPU claims those
bits in 64-slot groups and drains ordered commands across backpressure.

Guest PID 1 allocates records for the negotiated count at startup. It parks
idle detached services in Linux epoll, watching output pipes until both
close, then the pidfd. Readiness or a command removes those watches before
processing or reuse. The outer poll includes console, bridge, epoll and
only active descriptors for setup, timers, streams and child processes.
DNS and cgroup operations use the
service slot index. The staged archive and OverlayFS lower use the
[shared base index](#image-base-lifetime).

Wick v1 preserves the two-slot greetings `1 PAIR`, `1 PAGE` and `1 SYNC`
followed by LF. Other capacities append a space and a canonical decimal
count before LF, for example `1 PAIR 1000`. For pooled service frames in
both directions, byte offset 1 selects a bank of 128 slots. The original
space selects bank zero and ASCII `1` through `7` select the rest.
Volume and session commands retain their space. Each bank repeats the
same local IDs. Slots 1 through 9 use ASCII digits and slots
10 through 32 use lowercase `a` through `w`. Slots 33 through 128 use raw bytes
`0x80` through `0xdf` on the binary console. Uppercase `V` remains reserved
for volume replies. Both endpoints reject IDs outside the negotiated pool.
Staged exec filenames include the bank, local ID and serial in hex. The
private subnet is 10.74.0.0/22 and slot 1000 uses 10.74.3.233. The veth
MAC includes both variable address bytes.

Use `-Dwick-parity=true` (two vCPUs and 8 GiB) for large pools. The launcher
checks for 128 MiB plus 1 MiB per slot in guest RAM and a host descriptor
limit of at least 128 plus three per slot. Guest PID 1 raises its file limit
when needed to cover 64 plus 16 descriptors per slot. These startup checks
estimate overhead for shared-image sleepers. They do not reserve resources
or account for arbitrary application memory and simultaneous attachments.
The pool keeps at most 128 distinct image bases. A new digest returns
HTTP 409 when all bases are pinned. Existing digests remain reusable. In the
non-managed dense pool probe each cached manifest uses a guest tmpfs lower capped at 72 MiB. With 32 distinct
images those lowers alone could use 2.25 GiB.
The [capacity check](BENCHMARKS.md#idle-service-capacity) uses one shared image.
The 256 MiB profile can exhaust guest RAM well before the slot limit.
The [Compose fixture](COMPOSE.md#hardware-acceptance) exercises the larger
pools with both shared images and concurrent preparations.

### Two-slot performance check

Apple Silicon, ReleaseSafe, one vCPU, 256 MiB, Linux 6.12.121-wisp,
Docker CLI 29.10.2, Alpine ARM64
`sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a`.
Run the `wick-cli` command below with `--architecture pair /absolute/output.csv`
in place of `--pair`. Each run used three warmups and 30 samples per
operation. Times are median / p95 in milliseconds. The baseline binary
was built from a97d83d. The first pass ran baseline then pool. After cleanup
of the integration code the second pass ran the final pool then baseline.

| Operation | Baseline 1 | Pool 1 | Final pool | Baseline 2 |
| --- | ---: | ---: | ---: | ---: |
| Warm API create through removal | 1.459 / 1.764 | 1.386 / 1.516 | 1.640 / 1.933 | 1.630 / 1.998 |
| Idle API exec | 0.534 / 0.615 | 0.504 / 0.529 | 0.568 / 0.628 | 0.549 / 0.656 |
| Exec during sibling image cache miss | 0.821 / 1.048 | 0.613 / 0.816 | 0.740 / 1.018 | 0.792 / 1.024 |

The final comparison put the lifecycle median within 1% and idle exec
within 4% of the baseline. All 30 competing cold creates were still busy
when the client submitted exec 2 ms later. Run-to-run variation was larger
than the lifecycle difference. These measurements establish a two-slot
control for later scaling work.

With `-Dwick-parity=true` (two vCPUs and 8 GiB), a separate pool-first
comparison used the same fixture and sample counts. Warm lifecycle was
1.988 / 2.281 ms against 1.970 / 2.243 ms before the refactor. Idle exec
was 0.665 / 0.728 ms against 0.652 / 0.712 ms. Exec during sibling image
cache misses was 0.830 / 0.951 ms against 0.842 / 0.984 ms. These small
differences do not establish a speedup. The two profiles change both RAM
and CPU count, so compare builds within each profile.

## Two detached services

Use the opt-in `pair` session for two simultaneous image workloads on one
Docker socket in one ARM64 VM. The normal `serve` session still handles
foreground commands, published ports and persistent volumes. Pair mode
supports both detached and [attached runs](#attached-runs-in-a-service-pool).
Each service has a private network namespace.
Choose `--network wick` on both to enable the [private bridge and DNS](NETWORK.md#private-pair-network).
Default and `none` stay isolated. Enable [pair publishing and volumes](VOLUMES.md#two-service-check)
to expose one service on loopback and attach persistent data. Use trusted
images and disposable data.

Run the live Alpine test or start a manual session with a separate private
store and an optional [project grant](PROJECTS.md).

```sh
work=$(mktemp -d /private/tmp/wick-pair.XXXXXXXX)
mkdir "$work/stage" "$work/store" "$work/project"
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel/Image --pair
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel/Image pair \
  "project-ro=$work/project" "store=$work/store"
```

Export the printed DOCKER_HOST in a second terminal.

```sh
docker run -d --network wick --name alpha --pids-limit 8 alpine sleep 300
docker run -d --network wick --name beta --pids-limit 6 alpine sh -c \
  'printf "HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nbeta\n" | nc -l -p 8080 >/dev/null; sleep 300'
docker exec alpha wget -qO- http://beta:8080/
docker ps
docker exec alpha sh -c 'echo alpha >/tmp/name'
docker exec beta test ! -e /tmp/name
docker stop -t 0 beta
docker rm beta
docker exec alpha cat /tmp/name
```

- Created and exited containers hold their slots until removal. Duplicate
  names (case-insensitive in pair mode) and a third create return HTTP 409. Only one live service can hold
  the project grant. Read-only and writable grants remain host-enforced.
- Each slot has its own atomic launch record, exec sequence, private writable
  root, process namespace, cgroup directory and retained client descriptors.
  The listener and image store belong to the primary session. One lifecycle
  worker serializes Docker requests while both services run in the guest.
- Wick v1 replies to HELLO with PAIR after any volume inventory scan. PID 1 polls the console and both
  services in a single loop. The VM owner sends DET or PUB, exec and stop in
  order per slot. The console digits 1 and 2 identify slots. Random Docker
  IDs identify container generations. The guest reaps the service and exec
  launcher and removes the cgroup before reporting exit. It waits for ACK
  while consuming any crossing commands. The host retires pending controls
  for that slot before issuing ACK. STOP can acknowledge the final exit.
- Shutdown gives live services a short grace period, drains final exec
  inspections and releases the guest before closing the socket and stage.
  Losing the VM terminates the pair session. No active job is replayed.
- The live test checks isolated logs, working directories and files,
  independent PID enforcement, concurrent exec, a failed executable,
  repeated slot reuse, stale IDs, host edits and shutdown with two active
  execs. The harness verifies one boot and no leftover socket or staged files.

### Host event loop

The pair worker owns one [libxev kqueue loop](https://github.com/mitchellh/libxev/blob/451a2bc03644c2b70fb28a808313d12989bfa8e3/src/backend/kqueue.zig)
per session. Zig fetches the pinned source on the first build. No system
installation is required. The loop handles listener readiness, cancellation,
signals, guest notifications and eight independent 32 KiB HTTP buffers.
Additional readers receive HTTP 503 at capacity. A 15-second inactivity
timer shuts down idle sockets. Each slot stays reserved through the read
completion so late EOF cannot target a reused descriptor.

Callbacks record readiness. The lifecycle worker dispatches one request
at a time and transfers retained descriptors to the existing wait, stop
or exec state. A partial request no longer occupies the worker. Pulls and final launch-file staging
remain synchronous. Archive preparation runs on separate threads. After cancellation the owner
joins the worker before destroying the loop and closing partial requests.

The live `--pair` check holds a partial request open during Docker exec,
fills all eight slots and checks overload and recovery. Substitute
`--pair-idle` to test SIGINT during a partial request without a registry
pull. Single-service sessions and the Linux agent still use poll.

### Detached exec

Docker CLI 29.10.2 `container exec --detach` (`-d`) uses the Engine v1.52
`ContainerExec` request with no output attachments and `ExecStart` with
`Detach: true`. Wick returns HTTP 200 without an upgraded socket. The guest
continues running the exec, discards its output, and reports the exit status
for `ExecInspect`. Detached output is separate from container logs. The
existing one-exec-per-container limit also applies to detached commands.
Run `python3 src/wick/harness/exec_detach_test.py zig-out/bin/wick` against
an installed runtime to check this behavior and stopping with an exec active.

## Compose process settings

With a disposable managed engine and a cached Alpine image, run
`python3 src/wick/harness/compose_process_test.py "$PWD/zig-out/bin/wick" /absolute/path/to/socket alpine`.
The probe checks supplementary groups, the file creation mask and open-file
limits in both the service and exec. It also checks that a private PID 1
forwards the configured stop signal and returns the application's exit code.
The init runs after the normal credential and isolation setup and closes
its inherited descriptors. Shared PID namespaces cannot request it.
