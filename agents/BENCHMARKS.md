# Warm container architecture review

2026-12-13, Wick 9d10ff6 plus the Python harness in this change.
[Raw samples in nanoseconds](architecture-samples.csv) include 30 observations
per measured operation. Empty cells indicate unmeasured combinations.

**Keep the shared VM. Fix image preparation and live mounts before Compose.**
Wick starts a process in an existing container quickly. Starting a container
from a cached image takes about 20 times as long as on Kiri and blocks
unrelated API work. The file tests show a second cost hidden by fast exec.

## Results

Milliseconds, median / nearest-rank p95. Lower is better.

| Operation | Wick pair | Wick serve | Kiri | Colima |
| --- | ---: | ---: | ---: | ---: |
| CLI exec true | 14.12 / 14.80 | 13.71 / 14.50 | 14.27 / 14.67 | 28.60 / 31.27 |
| API exec true | 0.98 / 1.06 | 0.96 / 1.03 | 0.58 / 0.66 | 13.76 / 15.97 |
| CLI run --rm true | — | 65.79 / 68.40 | 16.06 / 16.48 | 67.67 / 79.17 |
| API create through removal | 52.35 / 53.74 | — | 2.60 / 2.84 | 55.91 / 64.64 |
| Create alone | 46.12 / 47.43 | — | 0.76 / 0.83 | 11.85 / 16.15 |
| API exec 2 ms after sibling create sent | 44.76 / 46.31 | — | 0.54 / 0.62 | 22.27 / 28.14 |
| Stat 256 guest-local files | 14.60 / 15.31 | 14.04 / 14.95 | 14.80 / 15.63 | 28.69 / 31.29 |
| Stat 256 mounted files | 28.26 / 29.70 | 27.56 / 29.92 | 14.80 / 18.58 | 32.65 / 34.36 |
| Hash 256 guest-local files | 15.82 / 16.52 | 15.21 / 15.88 | 16.04 / 17.13 | 30.11 / 32.93 |
| Hash 256 mounted files | 46.68 / 47.96 | 45.41 / 47.25 | 28.80 / 33.73 | 48.46 / 50.52 |

**Overlap matters.** At the 2 ms probe, all Kiri creates had already returned
(`after.*`). All Wick and Colima creates were outstanding (`busy.*`). The
probe measures responsiveness at a fixed offset. It cannot tell us how
Kiri handles exec while still inside create. Wick's median **exec create**
request alone took 43.72 ms under contention, up from 0.24 ms. Exec start
through EOF took 1.10 ms, up from 0.74 ms. This locates the main delay
before the guest executes the sibling command.

**Mount penalty.** Taking the median of each round's mounted time minus
its guest-local time removes much of the CLI overhead. Stat added 13.62 ms
on Wick pair, 3.89 ms on Colima and effectively zero on Kiri. Reading and
hashing added 30.94, 18.30 and 12.72 ms respectively. Wick's end-to-end
times narrowly beat Colima here because its exec path is faster. The
guest-local filesystems and cache policies differ. These results measure
the developer workflow, not individual filesystem syscall latency.

## Decisions and next experiments

1. **Warm launch.** [Server.handleSlot](../wick/server.zig) calls
   [Store.stageMounted](../wick/image.zig) synchronously from request
   dispatch. Every warm create revalidates cached bytes, inflates layers,
   checks their uncompressed hashes and [writes the launch file](../wick/launch.zig).
   The [guest](../wick/rootfs.zig) also rebuilds a private root. The timings
   isolate the create endpoint. They do not apportion it among those steps.
   Instrument bytes and time per step first. Compare a verified immutable
   guest-local lower layer with a private writable upper against the present
   path. Check whiteouts, writable isolation, corruption, cleanup and eviction.
2. **Responsiveness.** Keep blocking image work off the libxev worker.
   Bound queued work and memory, reserve the slot until completion, and
   cancel safely on disconnect or shutdown. Re-run the fixed-delay probe
   with cache hits and misses. Check busy p95 against idle p95 even if the
   lifecycle median improves. The evidence does not justify replacing libxev.
3. **Mounted files.** Count lookups, attributes, opens, reads and host
   wakeups per file. Compare batching or coherent invalidation against
   today's zero leases and direct I/O. Require the [project tests](PROJECTS.md)
   to keep passing, especially same-size edits and atomic replacement.
   Repeat Git and incremental builds before adopting any cache policy.

## Method and limitations

Apple M3 Pro, 18 GiB, macOS 27.2.1, Docker CLI 29.10.2. Engines ran
sequentially. Wick used ReleaseSafe, one vCPU, 256 MiB, Linux 6.12.121-wisp.
Colima 0.10.3 used VZ, VirtioFS, one vCPU, 2 GiB, Linux 6.8.0-117-generic,
Docker Engine 29.5.2. Kiri 0.3.2 reported two CPUs, 8 GiB configured with
dynamic ballooning and Linux 6.18.58. These are same-host observations
with unequal guest resources. They cannot establish relative hypervisor
efficiency. Cold boot, registry pulls, idle cost, sustained networking,
volume throughput, larger images and long-running concurrency remain open.

The [Python harness](../wick/architecture_bench.py) adapts the pinned
[kiri-bench lifecycle and API workloads](https://github.com/libracoder/kiri-bench/blob/a4e471cfe584f8aaaf5ba0166d7a00c21835a12a/kiri_bench.py#L265-L397).
It uses ARM64 Alpine, three warmups per operation, then 30 samples. The
observed index was `sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc`,
ARM64 manifest `sha256:ca854714302d4ae20c984954864dd1e314230ddbf2164d78300429d975f9c306`.
The harness uses the mutable alpine tag. Verify matching digests on reruns.

- All containers use network none. API lifecycle keeps a sleeping sibling
  and times create, start, wait for zero exit and delete. CLI run is isolated
  because pair only accepts detached starts. Serve accepts one active
  container. The two Wick columns cover different session modes.
- Each API call uses a fresh Unix socket, v1.52 on Wick and Colima, v1.47
  on Kiri. Exec timing includes create and attached start through EOF.
  Exit inspection runs outside the timer. CLI timings include process startup.
- File tests alternate location order, run via CLI exec and verify counts
  and SHA-256 output over identical 256 × 1 KiB files. The live mount is
  read-only. Guest-local means a copy in the container's /tmp.
- The table uses the last complete trial per configuration. Earlier trials
  without the contention check measured API lifecycle medians of 54.53 ms
  on Wick and 54.10 ms on Colima. Kiri's first trial measured 2.61 ms.
  Small differences between runs are insufficient evidence of a win.

## Reproduce

Use a disposable engine, no competing workloads and a fresh output path.
Run Wick on Apple Silicon with the [pinned kernel](KERNEL.md).

```sh
work=$(mktemp -d /private/tmp/wick-bench.XXXXXXXX)
mkdir "$work/stage" "$work/share"
for mode in serve pair; do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
    -Doptimize=ReleaseSafe -- zig-out/kernel/Image --architecture "$mode" "$work/$mode.csv" || exit 1
done
```

For each other engine start it separately and pass its explicit socket
path and a directory shared with its VM. The harness creates a unique
subdirectory, names its own containers and writes one long-form CSV per
run. A failed run may leave partial data. The checked-in CSV pivots these
rows by engine and zero-based sample number. Do not pool different modes.

```sh
python3 -B wick/architecture_bench.py kiri "$HOME/.kiri/run/docker.sock" "$work/share" "$work/kiri.csv"
python3 -B wick/architecture_bench.py colima "$HOME/.colima/$profile/docker.sock" "$work/share" "$work/colima.csv"
```
