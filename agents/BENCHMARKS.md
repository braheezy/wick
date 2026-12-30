# Warm container architecture review

## Current comparison

For focused experiments, see [managed launch and block I/O](#managed-launch-and-block-io)
and [API exec with a shorter seccomp filter](#api-exec-with-a-shorter-seccomp-filter).

<!-- wick-bench:start -->
Apple M3 Pro, 2 vCPUs and 8 GiB per VM, December 28, 2026.
Wick `d620bf7` ReleaseSafe, Kiri 0.3.4 (HVF), Colima 0.10.3, Docker CLI 29.10.2.

Median / slow tail (p95 latency, p05 throughput).

| Workload | Wick | Kiri | Colima |
| --- | ---: | ---: | ---: |
| Run a container (ms) | 16.654 / 19.895 | 16.096 / 17.034 | 78.766 / 86.629 |
| Exec in a container (ms) | 15.285 / 16.726 | 15.117 / 15.841 | 31.597 / 37.007 |
| API lifecycle (ms) | 1.459 / 1.741 | 2.056 / 2.351 | 57.917 / 65.165 |
| API exec (ms) | 0.439 / 0.541 | 0.541 / 0.635 | 14.179 / 19.601 |
| Pull a cached image (ms) | 125.804 / 207.089 | 194.399 / 240.127 | 1397.090 / 1512.624 |
| Build an image (ms) | failed | 409.212 / 433.786 | 400.071 / 434.265 |
| Read a bind mount (MiB/s) | 20202.917 / 19566.490 | 19376.141 / 16680.003 | 2586.685 / 2405.078 |
| Write a bind mount (MiB/s) | 1998.227 / 1882.684 | 1789.822 / 1573.751 | 337.652 / 327.014 |
| Read a volume (MiB/s) | 21712.932 / 18157.370 | 21597.870 / 20948.585 | 8402.327 / 7789.047 |
| Write a volume (MiB/s) | 1647.821 / 1037.407 | 1835.239 / 1665.037 | 347.175 / 285.059 |
| Standard output (MiB/s) | 314.121 / 308.681 | 337.531 / 335.051 | 70.205 / 58.474 |
| Standard input (MiB/s) | 151.795 / 150.815 | 117.350 / 104.722 | 121.731 / 116.453 |
| Batch lifecycle (containers/s) | 43.687 / 43.059 | 21.733 / 21.018 | 4.726 / 4.715 |
| Parallel runs (containers/s) | 181.662 / 176.730 | 167.905 / 164.505 | 14.899 / 14.604 |
| One stream (Gbit/s) | 4.383 / 4.192 | 12.072 / 7.726 | 3.429 / 3.403 |
| Four streams (Gbit/s) | 3.509 / 3.404 | 12.441 / 12.339 | 3.502 / 3.390 |
| HTTP connections (requests/s) | 3081.999 / 2987.220 | 3245.120 / 3074.980 | 1947.594 / 1832.050 |
<!-- wick-bench:end -->

[Individual samples](benchmarks.json) · [Local runner](../src/wick/harness/site_bench.py)

The three engines ran sequentially in the order Colima, Wick, Kiri. Each test
had three warmups and 30 measurements for CLI run, CLI exec and the two API
workloads, five for everything else. The five-sample tail is the worst result.
These are warm VM measurements. No VM startup time is included.

- Run launches a cached Alpine container with networking disabled. Exec runs
  `true` in a sleeping container. Both include Docker CLI overhead. API lifecycle
  covers create, start, wait and remove. API exec covers create and attached
  start through stream closure. The harness checks exit status after timing.
- Batch lifecycle includes starting 20 containers, collecting stats and removing
  them. Parallel runs time four concurrent short-lived containers.
- Bind and volume tests write 1 GiB with fsync and read it back from a warm
  cache. The harness verifies the host file size for bind mounts. Stream
  tests transfer 200 MiB per invocation.
- Pull contacts the registry even with cached layers. Build runs Docker Buildx
  with its default builder, three RUN steps, no build cache and local loading.
- iperf3 tests last five seconds. The HTTP test opens 200 connections to nginx.

### December 28, 2026 run notes

Wick `d620bf7` used Linux 7.4 with adaptive bind verification and the
balanced seccomp filter. The site suite runs CLI exec, API lifecycle and
API exec in that order with one sleeping container. The [focused exec
comparison](#api-exec-with-a-shorter-seccomp-filter) uses a different
lead-in and more samples. The table uses only the site suite.

Kiri 0.3.4 logged HVF startup with 2 vCPUs and 8192 MiB configured.
Dynamic memory ballooning remained enabled. Its optional domain listeners
reported port conflicts. HTTP and iperf3 use separate ephemeral loopback
ports. Kiri reported that NAT was unreachable and published ports fell
back to vsock. The network rows reflect that configuration.
The harness uses Docker API v1.47 on Kiri and v1.52 on Wick and
Colima. Kiri and Colima reported Alpine index `deacde40308b`, whose
Linux ARM64 entry matches Wick's manifest `b5ac4df5e996`.

Colima used VZ and VirtioFS. Free space on the Mac fell below 1 GiB near
the end of Colima's storage tests and returned to 18 GiB after the profile
was deleted. The effect on Colima's results is unknown.

Wick rejected the default Buildx builder's container security options
during the first warmup. The failed row covers Docker Buildx only.
The suite does not exercise the native Wick builder.

### December 27, 2026 run notes

The host’s default 2 GiB Colima instance remained running. A separate
Colima 0.10.3 VM used VZ, VirtioFS and Docker Engine 29.5.2. Its first
bind test wrote to a guest-local directory, so only the corrected rerun
under the shared Mac home directory is included. The Docker CLI Buildx
test on Wick failed during warmup with `unsupported container security options`.
This test does not measure the native Wick builder.

Kiri 0.3.4 uses dynamic memory ballooning. The direct API calls use v1.47
on Kiri and v1.52 on Wick and Colima. Kiri and Colima reported Alpine
index `deacde40308b`. Its Linux ARM64 entry matches Wick’s manifest
`b5ac4df5e996`. The host network client was iperf3 3.22.2.

### December 27 storage repeat

Ran the same harness with `--engine wick` then `--engine kiri` in a fresh
output directory. Managed Wick `6c1ed93` ReleaseSafe and Kiri 0.3.4 used
the same host, CPU and memory settings and Alpine manifests as above.
Kiri ran Virtualization.framework (`kiri vm status` reported
`VZNATNetworkDeviceAttachment`). [Kiri 0.3.4](https://github.com/libracoder/kiri/releases/tag/v0.3.4)
offers Hypervisor.framework as an option. The [default changed later](https://github.com/libracoder/kiri/commit/140d5bc103).

| MiB/s, median / minimum of five | Wick | Kiri |
| --- | ---: | ---: |
| Bind write | 1739 / 1632 | 1856 / 1718 |
| Bind read | 4508 / 4346 | 15997 / 14516 |
| Volume write | 1676 / 1024 | 1679 / 564 |
| Volume read | 15019 / 14443 | 20749 / 20146 |

Wick's write medians varied sharply between runs. The repeat does not
explain the first run's slowdown. Both read gaps persisted. The earlier
[18,365 MiB/s bind read](#writable-bind-default) used the serial server
with the generation kernel. The managed pool at `6c1ed93` used direct reads.

### Managed generation-aware binds

With the [paired streaming kernel](NOTES.md#balanced-live-binds), a
storage-only rerun of `Bench.storage("bind", ...)` on the same M3 Pro
measured 13,501 MiB/s median (13,420 minimum) across fresh launches
and 1,734 MiB/s median writes. Three warmups precede five timed 1 GiB
operations. Repeating the read via `docker exec` in one sleeping container
measured 18,820 MiB/s median. The final build repeated at 14,291 MiB/s
across launches, 1,784 MiB/s writes and 18,924 MiB/s via `docker exec`.
The latter excludes container startup. These warm runs do not characterize cold reads or cache expiry.
The December 27 matrix at `8084ecc` predates this change.

### Kiri 0.3.4 backend comparison

December 27, 2026, M3 Pro. Managed Wick with generation-aware binds,
ReleaseSafe. Fresh homes, 2 vCPUs and 8 GiB each. Ran one engine at a
time with Docker 29.10.2 and the same ARM64 Alpine manifest as above.
For each Kiri run set HOME, KIRI_DATA_DIR and KIRI_SOCKET to disposable
locations and KIRI_CPUS=2, KIRI_MEMORY_MIB=8192. Set KIRI_VMM=hvf on
[the daemon](https://github.com/libracoder/kiri/blob/v0.3.4/crates/kiri-vmm/src/apple.rs#L210-L216)
before starting the engine. Verified the HVF startup message and absence
of a new VZ process. The VM status command printed the VZ network label
on both backends. Kiri's optional domain listeners reported port conflicts.

| Workload | Wick | Kiri HVF | Kiri VZ |
| --- | ---: | ---: | ---: |
| Bind read MiB/s | 13,745 | 19,683 | 19,381 |
| Bind write MiB/s | 2,001 | 2,338 | 2,038 |
| Volume read MiB/s | 16,059 | 21,946 | 21,152 |
| Volume write MiB/s | 1,791 | 1,636 | 1,948 |
| Bind read via exec MiB/s | 20,036 | 20,753 | 20,169 |
| 60 bind reads, aggregate MiB/s | 12,106 | 19,718 | 18,640 |
| 60 bind reads, p95 ms | 198.15 | 54.51 | 59.16 |
| Run true, no mounts, ms | 31.70 | 17.26 | 16.43 |
| Run true, Mac bind, ms | 30.50 | 17.64 | 16.84 |
| Run true, named volume, ms | 31.41 | 17.27 | 16.51 |

Storage order was HVF, Wick, VZ. Used `Bench.storage` with three warmups
and five timed operations, plus `measure_refills` between the bind and
volume rows and five timed exec reads in a sleeping container. Wick
exceeded 120 ms at passes 3, 15, 27, 39 and 51, consistent with periodic
expiry. In fresh VMs, rotated the three launch variants for three warmup
and 30 timed rounds of `docker run --rm --network none ... alpine true`.
All rows are medians except the 60-pass rows. The launch difference also
appears without a mount. These timings do not isolate filesystem cost.

A separate held-container check warmed a host-created GiB, overwrote
the first four bytes from macOS three times, restored mtime after each
edit and read the first MiB via a fresh exec after each change. Wick
returned all three markers immediately. Both Kiri configurations returned
the previous marker on the second edit. This small probe measures immediate
visibility in one sequence, not a general stale-read rate.

### Managed launch and block I/O

December 27, 2026. Same M3 Pro, Docker CLI and Alpine as above. Each
configuration ran twice with 2 vCPUs and 8 GiB, one VM at a time. Both Wick builds
used ReleaseSafe and generation-aware binds. The baseline was `9740d31`.
After tuning, the order was Wick, Kiri HVF, Kiri HVF, Wick. Each Kiri
0.3.4 daemon logged HVF startup. The December 27 three-engine run at
`8084ecc` predates these changes.

| Workload | Wick before | Wick after | Kiri HVF |
| --- | ---: | ---: | ---: |
| Docker run (ms) | 33.86 | 17.78 | 16.88 |
| Four parallel runs (containers/s) | 93.89 | 168.41 | 160.72 |
| API lifecycle (ms) | 2.36 | 1.87 | 2.19 |
| API exec (ms) | 0.71 | 0.65 | 0.60 |
| Exec with 500 shell forks (ms) | 44.29 | 44.44 | 52.58 |
| Bind write (MiB/s) | 1,647 | 1,793 | 1,839 |
| Bind read (MiB/s) | 14,243 | 18,590 | 20,042 |
| Bind read via exec (MiB/s) | 19,022 | 18,171 | 20,654 |
| Repeated bind reads (aggregate MiB/s) | 11,136 | 15,030 | 19,810 |
| Repeated bind reads (p95 ms) | 230.69 | 182.58 | 54.63 |
| Volume write (MiB/s) | 1,518 | 1,833 | 1,646 |
| Volume read (MiB/s) | 14,643 | 19,957 | 21,768 |
| Volume via exec, buffered write (MiB/s) | — | 1,486 | 1,952 |
| Volume via exec, direct read (MiB/s) | — | 4,512 | 2,581 |
| Volume via exec, direct write (MiB/s) | — | 1,760 | 684 |

Pooled medians after three warmups per run, 30 timed samples per run for
Docker run and both API rows, five for the other medians. Repeated reads
use all 120 launches across two 60-pass loops. Eight tuned Wick passes
exceeded 120 ms versus zero on Kiri. They occurred on passes 6, 20, 35
and 50 in one run and 6, 21, 35 and 50 in the other. The 0.92–1.08 s
spacing matches Wick's one-second expiry. The remaining passes averaged
58.0 ms versus Kiri's 51.7 ms, so eliminating the spikes alone would
still leave a gap. Kiri [documents a 15-second lease](https://github.com/libracoder/kiri/releases/tag/v0.3.4).
The immediate edit probe above illustrates why freshness also matters.

Ordinary storage rows include a new container per 1 GiB operation.
Volume exec rows use 256 MiB in one container with a named volume. All
writes include fsync. Direct I/O bypasses the guest page cache only.
These numbers include CLI time and host caching. Write results depend on
the workload. Wick led both 1 GiB volume write rounds, while Kiri led
both 256 MiB buffered write rounds.

- A 72-launch guest trace spent 506 ms in the phase containing cgroup
  migration before exec. A tight attached API loop hid most of it.
  With 20 ms between launches, median completion after the start reply
  fell from 18.80 to 3.24 ms. The two tuned rounds varied from 7.14 to
  2.20 ms. With only the [cgroup2 favordynmods option](https://github.com/gregkh/linux/blob/v6.12.121/Documentation/admin-guide/cgroup-v2.rst#L187-L194)
  enabled, the two medians were 2.45 and 2.58 ms. Keep the fork probe
  because the kernel trades some process creation cost for cheaper migration.
- Combining the existing WICKIMG2 header, length and settings reduced
  filesystem submissions from 1,039 to 895 on the same 72-launch workload,
  exactly two per launch. The layer cursor still follows the declared length.
- A separate before/after/after/before test isolated the block change
  with both launch optimizations enabled. Advertising bounded scatter/gather
  and transferring each validated staged payload as one span increased
  direct reads from 1,437 to 4,417 MiB/s and direct writes from 693 to
  1,814 MiB/s. Buffered writes went from 1,692 to 1,643 MiB/s. The final
  comparison also checked random data copied with odd-sized and direct I/O.

An independent rebuild repeated at 17.38 ms for Docker run and 4,709
and 1,780 MiB/s for direct reads and writes. API exec hit 1.24 ms in
that run. A follow-up with three sets of 30 execs per VM in tuned,
baseline, baseline, tuned order measured 0.63–0.71 ms across all sets.
There is no clear improvement in exec latency.

Reproduce with the [managed runner](../src/wick/harness/managed_bench.py).
Each command uses a temporary home, pulls Alpine and records its digest.
Compare the profiles before pooling. Use fresh output paths.

```sh
zig build wick-runtime -Dmanaged -Doptimize=ReleaseSafe
out=$(mktemp -d)
probe=src/wick/harness/managed_bench.py
python3 "$probe" "$out/wick1.jsonl" --wick zig-out/bin/wick
python3 "$probe" "$out/kiri1.jsonl" --kiri-hvf
python3 "$probe" "$out/kiri2.jsonl" --kiri-hvf
python3 "$probe" "$out/wick2.jsonl" --wick zig-out/bin/wick
```

### Cached container launch with shared settings

December 28, 2026. The target is 15 ms for the complete
`docker run --rm --network none alpine true` command. CLI runs include
client startup, completion and automatic removal. The image is cached
and the VM is running. On this M3 Pro, Docker 29.10.2 took a median
16.07 ms across 120 diagnostic runs against a temporary Unix socket
server that immediately replied to ping, create, attach, wait and start
without launching a container. The first connection arrived at 13.79 ms.
That test includes socket and fixture overhead. It estimates client cost
on this host and is excluded from the VM results.

Compared `cca5a3c` and the [shared settings path](DETACHED.md#image-base-lifetime)
with the same Linux 7.4 kernel, ReleaseSafe, 2 vCPUs, 8 GiB and Alpine
manifest `b5ac4df5e996`. Kiri 0.3.4 logged HVF startup and reported
`deacde40308b` for Alpine. One VM at a time, three warmups per row,
30 timed samples per VM (five for parallel). The first round used
baseline, updated, Kiri, Kiri, updated, baseline. The second used updated,
Kiri, baseline, baseline, Kiri, updated. Pooled medians unless marked.

| Workload | Wick before | Wick after | Kiri HVF |
| --- | ---: | ---: | ---: |
| Docker run median (ms) | 18.75 | 18.70 | 17.83 |
| Docker run p95 (ms) | 21.75 | 38.55 | 21.05 |
| Four parallel Docker runs (containers/s) | 146.44 | 139.39 | 156.32 |
| API lifecycle (ms) | 2.13 | 1.99 | 2.27 |
| Attached API (ms) | 2.55 | 2.12 | — |
| Native Wick run (ms) | 10.03 | 9.02 | — |
| Native Wick run p95 (ms) | 14.32 | 22.64 | — |

The Docker target was missed. The third updated VM had a 34.95 ms
Docker median and 95.05 ms p95. Its native and API medians also rose
to 19.84 and 5.96 ms. All samples remain in the table. The cause of
that slowdown is unresolved.

A follow-up ran updated, baseline, baseline, updated with a client-only
`docker --version` control before each Docker run, followed by native
run, attached API, and every fifth iteration a four-way parallel batch.
Three warmups of all five operations and 100 timed iterations per VM.
This time the large p95 increase did not repeat.

| 200 samples per build | Before median (ms) | After median (ms) | Before p95 (ms) | After p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| Docker version | 13.36 | 13.46 | 14.05 | 14.08 |
| Docker run | 18.10 | 17.78 | 18.97 | 18.52 |
| Native Wick run | 9.84 | 9.01 | 10.49 | 9.55 |
| Attached API | 2.75 | 2.43 | 3.16 | 2.73 |

Each VM ran 401 containers including warmups. Both baseline logs counted
3,198 filesystem submissions and both updated logs counted 391, seven
fewer per launch. Prepared settings now travel in the exclusive PIPE
startup window when eligible. The native CLI also initializes two large
response buffers on demand. All CLI measurements use the selected
engine's socket via `DOCKER_HOST`. The API lifecycle row explicitly
removes the container, while attached API uses automatic removal.

Repeat the launch-only workloads with a fresh output path for each VM.

```sh
zig build wick-runtime -Dmanaged -Doptimize=ReleaseSafe
out=$(mktemp -d)
probe=src/wick/harness/managed_bench.py
python3 -B "$probe" "$out/wick.jsonl" --launch --wick zig-out/bin/wick
python3 -B "$probe" "$out/kiri.jsonl" --launch --kiri-hvf
```

### API exec and test order

December 28, 2026. API exec times two requests against an Alpine
`sleep 300` container with networking disabled. The first creates an
exec for `true`. The second starts it and waits for the attached stream
to close. Each sample checks the exit status outside the timer.

The original full suite ran a Wick-only attached launch probe between
API lifecycle and exec. It ran 33 launches back to back and another 33
with a 20 ms gap. Kiri went straight from lifecycle to the sleeping
container. The [managed runner](../src/wick/harness/managed_bench.py)
now runs the Wick probe after exec and fork. The launch-only option
still includes the probe.

To check the effect, run four fresh VMs per build, one at a time.
Within each Wick VM run four batches, each starting with API lifecycle
and creating a fresh sleeping container for exec. Insert the extra
probe before the container in batches 2 and 3, reversing the order
on alternate VMs. Use three warmups and 30 timed execs per batch.
Kiri uses the shared sequence in all batches. The table pools 240
execs per Wick condition and 480 for Kiri. All times are microseconds.

| Build | Shared order median | Shared order p95 | After probe median | After probe p95 |
| --- | ---: | ---: | ---: | ---: |
| Archived block build, Linux 6.12.121 | 620 | 724 | 665 | 927 |
| Wick `cca5a3c`, Linux 7.4 | 693 | 1,473 | 840 | 2,098 |
| Wick `dc4a076`, Linux 7.4 | 688 | 810 | 739 | 1,020 |
| Kiri 0.3.4 HVF | 590 | 719 | — | — |

The extra probe raised the median on three of four current Wick VMs.
In the shared sequence the median create and start times were 111 and
576 µs on current Wick, 104 and 515 µs on the archived build, and 97
and 489 µs on Kiri. The builds differ in both kernel and runtime.

A separate rotation kept the original order and repeated four batches
on one sleeping container per VM. Across four VMs each, the first
batch median on current Wick was 732 µs and the next three pooled at
658 µs. The archived build measured 714 and 667 µs respectively.
Keep the first batch visible when reporting repeated exec timings.

Two complete runs per engine with the updated order measured 713 µs
median and 838 µs p95 for Wick, 679 µs median and 865 µs p95 for Kiri
HVF (60 execs each). Both used Docker 29.10.2, 2 vCPUs and 8 GiB on
the same M3 Pro. This change only affects benchmark order. Compare
the builds within each rotation before attributing a change to exec.

### API exec with a shorter seccomp filter

December 28, 2026. Linux 7.4 `kernel/seccomp.c` in
`seccomp_cache_prepare_bitmap` evaluates the filter for each syscall
number during installation. Wick now generates a balanced search over
87 boundaries from the same 195 unconditional allow entries. After the
architecture and argument checks, a lookup takes at most seven comparisons.

Compared managed ReleaseSafe builds on the same M3 Pro with Linux 7.4,
Docker 29.10.2, 2 vCPUs and 8 GiB. Ran fresh VMs one at a time in order
of updated Wick, baseline Wick, Kiri HVF twice, baseline Wick, updated
Wick. Each ran the shared launch and lifecycle rows, then five batches
of `api.exec` on one sleeping Alpine container. Each batch had three
warmups and 30 timed calls with exit status checked after timing.
Times in µs pool two VMs per row. The first 60 calls are included
in the 300 total.

| Build | First batch median | First batch p95 | All median | All p95 | Under 600 µs |
| --- | ---: | ---: | ---: | ---: | ---: |
| Wick `dc4a076` | 650 | 742 | 627 | 707 | 41/300 |
| Wick with balanced filter | 498 | 557 | 471 | 537 | 298/300 |
| Kiri 0.3.4 HVF | 543 | 616 | 567 | 653 | 225/300 |

Wick's median create time moved from 100 to 98 µs. Attached start
fell from 524 to 370 µs. Phase medians are calculated independently.
An earlier four-VM comparison with the same filter and 300 calls per
build measured 677 µs before and 506 µs after, with p95 of 743 and
583 µs respectively.

### Isolating buffered reads

December 27–28, 2026. Apple M3 Pro, 2 vCPUs and 8 GiB per VM, Docker
29.10.2 and the Alpine image above. Managed Wick `31b6233` ReleaseSafe
used Linux 6.12.121. Kiri 0.3.4 with HVF reported Linux 6.18.58. Both
reported 4 KiB pages and ARM atomics. The tests keep the default bind
freshness policies, including Wick's one-second expiry.

Use the [managed runner](../src/wick/harness/managed_bench.py) with
`--read-paths` to separate work inside Linux from the cost of launching a
container. Use fresh output paths and repeat in reverse order.

```sh
out=$(mktemp -d)
probe=src/wick/harness/managed_bench.py
python3 "$probe" "$out/wick.jsonl" --read-paths --wick zig-out/bin/wick
python3 "$probe" "$out/kiri.jsonl" --read-paths --kiri-hvf
```

Each VM creates a 1 GiB file with fsync on a named volume, then repeats
on a Mac bind. Inside a running container, BusyBox `dd` times 1 MiB reads
to /dev/null. The runner checks the byte count on every transfer. It
records the first three passes as warmups and includes all 30 subsequent
passes, including any refills. The /dev/zero control fills the same size
buffer without reading a file. It measures a different operation from
copying cached file data. Separate Docker exec and run probes time five
reads and five empty commands per mount after three warmups each.
The tables pool the timed samples across two fresh VMs per configuration.

| Median ms per GiB | Wick | Kiri HVF |
| --- | ---: | ---: |
| Volume, guest | 31.05 | 26.44 |
| Volume, exec | 46.56 | 41.30 |
| Volume, run | 48.38 | 43.49 |
| Bind, guest | 35.10 | 31.34 |
| Bind, exec | 52.84 | 46.32 |
| Bind, run | 53.00 | 48.23 |
| /dev/zero, guest | 39.92 | 42.83 |

The volume and bind differences were already present inside the guest.
Both [ext4](https://github.com/gregkh/linux/blob/v6.12.121/fs/ext4/file.c)
and the [generation reader](../guest/kernel/generation.h) reach
`generic_file_read_iter` for buffered reads. The shared path includes
page-cache lookup, reference counting and copying to userspace.
The benchmark does not attribute all of the difference to any one of them.

| Linux 6.12.121 experiment | Volume before → after (ms) | Bind before → after (ms) |
| --- | ---: | ---: |
| ARM64 LSE atomics | 31.05 → 30.72 | 35.10 → 34.49 |
| Prefetch next page's contents | 30.41 → 35.76 | 33.23 → 39.53 |
| Prefetch page metadata | 30.23 → 29.76 | 33.28 → 32.87 |

The first series ran baseline, LSE, Kiri, Kiri, LSE, baseline. Each
subsequent series ran candidate, baseline, baseline, candidate with the
original kernel config. Compare within a row as host performance varied.
LSE enabled `CONFIG_ARM64_USE_LSE_ATOMICS` in the streaming image. The
[page-cache trials](https://github.com/gregkh/linux/blob/v6.12.121/mm/filemap.c)
tested CPU hints only. The first prefetched every 128 bytes of the
next referenced page before `copy_folio_to_iter`. The second issued a
write hint for a folio pointer eight entries ahead in the same XArray
leaf under RCU before `folio_try_get`. Neither changed a lookup, disk
request or validation. The largest credible reduction was under 2%.
None of these hints went into the shipping kernel.

#### Volume cache fill control

In a separate ARM64 probe on the same two engines, a warm 1 GiB private
mapping copied through the same static musl memcpy to a reused 1 MiB
destination in 19.97 ms on Wick and 20.09 ms on Kiri. Ordinary reads
took 30.44 and 26.03 ms. Shifting the destination by 16 bytes changed
both by under 0.1 ms. Sending the file to /dev/null with sendfile took
6.11 and 3.05 ms. Each VM rotated the four operations for three warmups
and 20 measurements. The difference persists without delivering file
bytes to userspace. The syscall paths differ, so their times cannot be
subtracted to calculate an exact copy cost.

The [volume probe](../src/wick/harness/volume_cache.zig) tests how the
guest populated its cache. Use Zig 0.17.0 on PATH. The runner builds a
static ARM64 binary and executes it in an isolated Alpine container.

```sh
out=$(mktemp -d)
probe=src/wick/harness/managed_bench.py
python3 "$probe" "$out/wick.jsonl" --volume-cache --wick zig-out/bin/wick
python3 "$probe" "$out/kiri.jsonl" --volume-cache --kiri-hvf
```

The test times a 128 MiB volume file after a synced write, a series of
4 KiB reads with POSIX_FADV_RANDOM to suppress readahead, and 1 MiB
reads with POSIX_FADV_SEQUENTIAL. Both refills start from zero resident
pages. mincore must report all 32,768 pages resident before timing.
Each row pools two VMs, three warmups then 20 paired reads and sendfile
operations per VM. The order was Wick, Kiri, Kiri, Wick. Both engines
used 4 KiB guest pages throughout.

| Cache fill | Wick read ms | Kiri read ms | Wick sendfile ms | Kiri sendfile ms |
| --- | ---: | ---: | ---: | ---: |
| Synced write | 3.713 | 3.153 | 0.763 | 0.362 |
| 4 KiB with readahead suppressed | 3.676 | 3.744 | 0.761 | 0.732 |
| Sequential 1 MiB | 3.901 | 3.194 | 0.746 | 0.379 |

After each row, the guest requested eviction of one 4 KiB page per MiB.
Wick dropped 128 pages every time. Kiri dropped 0, 128 and 2 respectively
in both runs. Its advantage largely disappeared when both guests could
evict individual pages.

This is consistent with [Linux 6.18 ext4 large folios](https://github.com/torvalds/linux/blob/v6.18/fs/ext4/inode.c#L4824-L4854),
which let the kernel manage multiple base pages as a unit. Eviction
advice is best effort. The test cannot directly measure folio order or
isolate kernel version from filesystem configuration.

#### Linux 7.4 guest upgrade

December 28, 2026. On the same Mac, repeat the read-path probe with
Wick 6.12.121, Wick 7.4.0 and Kiri 0.3.4 HVF, then repeat in reverse.
All six VMs used the same ARM64 Alpine manifest, 2 vCPUs, 8 GiB and
4 KiB pages. Kiri reported index `deacde40308b` and Wick reported its
ARM64 entry `b5ac4df5e996`.
Wick used ReleaseSafe and the default generation checks on both kernels.
The [7.4 build](KERNEL.md) enables large file-cache folios. This comparison
includes the kernel upgrade and config change together.

| Median ms per GiB | Wick 6.12 | Wick 7.4 | Kiri HVF |
| --- | ---: | ---: | ---: |
| Volume, guest | 30.54 | 27.67 | 26.52 |
| Volume, exec | 46.55 | 43.01 | 41.22 |
| Volume, run | 47.68 | 46.86 | 43.43 |
| Bind, guest | 34.43 | 32.70 | 32.59 |
| Bind, exec | 55.98 | 48.86 | 47.01 |
| Bind, run | 52.46 | 50.67 | 49.02 |
| /dev/zero, guest | 37.96 | 37.23 | 40.71 |

Guest time fell 9.4% on volumes and 5.0% on binds. The 0.11 ms bind
difference between Wick and Kiri is too small to rank them confidently.
Kiri retained a lead on the volume and container-launch medians.
These timings preceded the serial-console fix in PID 1.

The 128 MiB volume probe ran in order 6.12, 7.4, 7.4, 6.12. Medians
pool 40 timed pairs per fill and kernel. Both repetitions agreed on
the number of 4 KiB pages evicted.

| Cache fill | Read ms, 6.12 → 7.4 | Sendfile ms, 6.12 → 7.4 | Pages evicted, 6.12 → 7.4 |
| --- | ---: | ---: | ---: |
| Synced write | 3.784 → 3.498 | 0.772 → 0.386 | 128 → 0 |
| 4 KiB with readahead suppressed | 3.846 → 3.906 | 0.763 → 0.781 | 128 → 128 |
| Sequential 1 MiB | 4.132 → 3.468 | 0.769 → 0.386 | 128 → 2 |

The 7.4 eviction pattern matched Kiri's. The sendfile gain disappeared
with readahead suppressed. This supports the large-folio explanation
for volumes. The eviction test covers ext4 only.

#### Managed storage after the 7.4 upgrade

After the serial fix, ran the full managed runner in Wick, Kiri HVF,
Kiri HVF, Wick order with the same guest resources and Alpine image.
Each median pools five timed transfers per VM after three warmups.
Bind and volume rows include a fresh container per GiB. The direct
tests use 256 MiB inside a running container and bypass the guest
page cache. The runner also checked random data after unaligned and
direct copies.

| Throughput (MiB/s) | Wick 7.4 | Kiri 0.3.4 HVF |
| --- | ---: | ---: |
| Bind read | 20,381 | 20,935 |
| Bind read via exec | 21,052 | 21,750 |
| Bind write with fsync | 2,075 | 1,805 |
| Volume read | 22,754 | 22,970 |
| Volume write with fsync | 1,882 | 1,907 |
| Volume direct read | 4,936 | 3,701 |
| Volume direct write with fsync | 1,237 | 152 |

Kiri led the short volume and bind read medians by about 1% and 3%.
Over two sets of 60 consecutive bind launches, Wick averaged 18,302
MiB/s and Kiri 20,773 MiB/s. The pooled p95 took 91.43 ms on Wick
and 50.80 ms on Kiri. The longer test includes periodic cache expiry.
Write throughput varied substantially. For example, Kiri's bind write
medians were 1,968 and 1,122 MiB/s. Treat those rankings as provisional.

#### What limits cached reads on Linux 7.4?

December 28, 2026, M3 Pro. Compared Wick `ab9da4f` ReleaseSafe with
Kiri 0.3.4 HVF, using the same ARM64 Alpine image, 2 vCPUs, 8 GiB and
4 KiB pages. Ran the following configurations in table order, then in
reverse, each in a fresh VM. Diagnostic kernels used the shipping config.
All files stayed unchanged during the reads. The controls that suppress
checks can return stale data on live projects. Keep them out of production.

The guest probe read a patterned 1 GiB file in 1 MiB chunks into a reused
buffer, checked a tag per chunk and verified the complete file before and
after the timed loops. Each VM used a synced named volume and a read-only
Mac directory bind. Guest medians pool 30 passes per VM after three warmups.
The launch columns use a separate 60 consecutive Docker runs per VM after
three warmups, each reading the bind with `dd`. They include teardown.
Throughput divides all 120 GiB by total elapsed time, including stalls.

| Configuration | Volume ms/GiB | Bind ms/GiB | Launch p95 ms | Launch MiB/s |
| --- | ---: | ---: | ---: | ---: |
| Wick | 29.67 | 34.82 | 114.43 | 16,626 |
| Skip one-second expiry | 29.19 | 35.98 | 63.18 | 18,364 |
| Skip per-read host observation | 30.07 | 32.24 | 153.08 | 15,642 |
| Skip expiry and observation | 29.42 | 33.14 | 56.36 | 19,553 |
| Skip periodic attribute refresh | 29.82 | 33.71 | 134.55 | 16,942 |
| Skip all three | 29.98 | 30.75 | 50.93 | 20,757 |
| Copy by folio, all checks enabled | 28.21 | 33.29 | 109.63 | 16,951 |
| Kiri HVF | 27.67 | 33.03 | 61.23 | 19,115 |

Eleven stock launches took over 100 ms. None did with expiry disabled
or on Kiri. Removing the per-read MMIO observation alone left eleven
slow launches, including one at 375 ms. Each Wick VM logged 200,255
observations with this check enabled and zero with it disabled.
The [one-second deadline](NOTES.md#balanced-live-binds) bounds reuse
after mapped host writes that can escape both watches and timestamps.

One instrumented VM timed Linux 7.4 `mm/filemap.c:filemap_read`.
Across the 30 timed passes, the median share inside
`copy_folio_to_iter` was 98.8% for ext4 and 96.1% for FUSE. These
fractions exclude the bind checks and container lifecycle. After each
of two 1.1 s pauses, invalidating the bind took 9.2–9.4 ms. In those
two passes `filemap_get_pages` averaged 49.3 ms and copying averaged
80.3 ms, versus 0.9 and 30.5 ms on immediate repeats. These are wall
times that include waits. Speeding up invalidation alone would leave
most of the refill cost.

Two additional VMs timed the checks directly. At 1 MiB per read, the
1,024 host observations took a median 2.13–2.15 ms per GiB and the
periodic attribute checks took 1.41–1.49 ms. At 128 KiB per read, the
8,192 observations took 18.15–18.19 ms. The observation timer includes
the eligibility test. Invalidation after idle varied more than in the
first trace, averaging 28.5 and 15.5 ms in these two VMs.

Linux 7.4 `lib/iov_iter.c:copy_page_to_iter` normally splits a large
folio into 4 KiB copies. The diagnostic in `mm/filemap.c` instead
called `copy_to_iter` once for a contiguous range larger than one page
within a folio, restricted to ARM64 without highmem and a single user
buffer. To control for host drift, alternated the two methods on the
same file descriptor for 60 timed pairs per mount in each additional VM.
All freshness checks stayed enabled. Median paired time fell 3.9% and
3.5% on volumes (120 of 120 pairs faster) and 3.0% and 3.3% on binds
(111 of 120 faster). The separate full-folio kernel passed unaligned,
EOF, vectored and partial-fault read checks on both mounts.

#### Streaming kernel with full-folio copies

December 28, 2026. Repeated the patterned file comparison on the same
M3 Pro with `ab9da4f`, the [locked guest](KERNEL.md) and Kiri 0.3.4 HVF,
then in reverse. The new [filemap edit](../guest/kernel/filemap.sed)
also retries the remaining bytes through the original page loop after
a partial user copy. The host and all freshness checks stayed unchanged.
Each Wick VM logged 216,647 host observations over the complete trial.
The post-idle medians pool six reads per VM, each after 1.1 seconds idle.

| Workload | Previous | Full folio | Kiri HVF |
| --- | ---: | ---: | ---: |
| Volume, guest ms/GiB | 28.41 | 27.62 | 26.96 |
| Bind, guest ms/GiB | 33.98 | 32.76 | 32.49 |
| Bind, 128 KiB calls, guest ms/GiB | 55.36 | 54.99 | 34.39 |
| Bind after idle, guest ms/GiB | 184.31 | 184.03 | 71.09 |
| Bind launch median ms | 51.93 | 51.58 | 50.34 |
| Bind launch p95 ms | 91.08 | 112.45 | 51.13 |
| Bind launch aggregate MiB/s | 17,766 | 17,683 | 20,383 |

With 1 MiB requests the warm guest medians fell 2.8% on volumes and
3.6% on binds. Both runs improved on each mount. Refill latency and
aggregate launch throughput were essentially unchanged. The p95 rose
with seven launches over 100 ms versus six previously and zero on Kiri.
The 128 KiB case still pays for eight times as many host observations.

In a separate comparison, raised Wisp's FUSE write limit and input buffer
from 128 to 512 KiB to allow larger read folios. Both hosts used the same
prototype full-folio kernel. Ran 128, 512, 512, 128 with the same guest
resources and launch loop. Bind throughput moved from 17,890 to 18,010
MiB/s. After each loop, ran three warmups and five timed 1 GiB writes
with fsync on a separate writable bind. Median write throughput rose
from 1,733 to 2,129 MiB/s, but aggregate throughput fell from 1,728 to
1,438 MiB/s. The slowest transfer dropped from 1,567 to 730 MiB/s.
Keep the 128 KiB write limit.

#### Managed bind refills

December 28, 2026. On the M3 Pro, ran Wick `a5c0ecb` ReleaseSafe with the
locked Linux 7.4 guest and Kiri 0.3.4 with HVF confirmed in the daemon
log, then repeated in reverse order. Both used 2 CPUs, 8 GiB, Docker
29.10.2 and the same arm64 Alpine image. Each run used a fresh home.

The [managed harness](../src/wick/harness/managed_bench.py) writes a
patterned 1 GiB file and mounts its directory read-only. Inside one exec,
check SHA-256, time six pairs of BusyBox `dd` reads with 1 MiB requests
and check SHA-256 again. Each pair starts after 1.1 s idle. The second
read follows immediately. Separately time 60 complete `docker run --rm`
launches per VM after three warmups. Check the byte count on every read.
Pool 12 pairs and 120 launches per engine. Throughput includes teardown
and all stalls.

| Engine | After idle ms | Repeat ms | Launch median ms | Launch p95 ms | Launches >100 ms | MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Wick | 192.18 | 35.00 | 49.38 | 84.91 | 6 | 18,668 |
| Kiri HVF | 72.75 | 37.28 | 47.70 | 48.64 | 0 | 21,417 |

The idle period crosses Wick's [one-second deadline](NOTES.md#balanced-live-binds).
Kiri's cache state after the pause is unknown. Compare elapsed times
without assuming both engines refilled the same number of pages.

```sh
out=$(mktemp -d)
probe=src/wick/harness/managed_bench.py
python3 -B "$probe" "$out/wick1.jsonl" --bind-refills --wick zig-out/bin/wick
python3 -B "$probe" "$out/kiri1.jsonl" --bind-refills --kiri-hvf
python3 -B "$probe" "$out/kiri2.jsonl" --bind-refills --kiri-hvf
python3 -B "$probe" "$out/wick2.jsonl" --bind-refills --wick zig-out/bin/wick
```

Tested three temporary host changes separately with the preceding
full-folio experiment's C guest probe and launch loop. Each row uses
two VMs per build in mirrored order. Host performance varied between
experiments, so compare each prototype only to its adjacent baseline.

| Change | After idle ms, stock → trial | Launch p95 ms, stock → trial | MiB/s, stock → trial |
| --- | ---: | ---: | ---: |
| Direct placement into guest folios | 149.51 → 195.79 | 122.79 → 163.22 | 16,747 → 15,893 |
| Stage a second queued read | 226.68 → 216.44 | 86.71 → 106.62 | 18,067 → 18,093 |
| Align staging payload to 16 bytes | 162.82 → 176.51 | 106.64 → 111.38 | 18,332 → 18,234 |

Direct placement handled 62,860 reads of 512 KiB. To locate the cost,
rotated four paths over 36 post-idle passes in one instrumented VM.
Each pass issued exactly 2,048 reads. Times are medians of per-pass
totals. Worker service includes request processing. Publication includes
copying staged bytes into guest RAM. These columns omit other costs.

| Path | Passes | Guest ms | Worker service ms | Publication ms |
| --- | ---: | ---: | ---: | ---: |
| Staged | 8 | 147.10 | 68.46 | 24.32 |
| Direct, coalesced `preadv` | 9 | 225.21 | 152.33 | 0.11 |
| Direct, `pread` for one span | 9 | 225.17 | 153.79 | 0.12 |
| Staged, poll worker 2,048 times after completion | 10 | 175.72 | 74.41 | 27.61 |

Direct placement saved 24 ms in publication but added about 84 ms
in worker service. The two-buffer trial overlapped 31,546 requests
using only reads already queued by Linux. Its 0.14% throughput gain
came with higher p95 latency. Keep single-buffer staging and the
existing deadline for mapped host writes.

A separate Mac-only probe measured the cost of checking every byte
against a resident 1 GiB anonymous buffer. The file was warm, held at
a fixed size and accessed in 512 KiB chunks. Cycled through all six
orders four times. Median `pread` plus copy took 69.84 ms. Replacing
the copy with `memcmp` took 75.94 ms. Comparing a resident shared file
mapping directly took 21.57 ms. Both comparison paths first detected
four one-byte mapped changes and verified their reversal.

The last figure excludes mapping setup, guest coordination, page
lookup and concurrent edits. It motivates testing whether unchanged
pages can survive expiry. A live host file can shrink during the scan.
Any prototype must handle this safely, bind each comparison to the
correct file and cached pages, and fall back to a refill on uncertainty.

#### Comparing cached folios on expiry

December 28, 2026. Tested a private request between Linux 7.4
`fs/fuse/file.c` and Wick on the same M3 Pro. The guest passes locked,
clean folios using `virtio_fs.c:sg_init_fuse_folios` as input. Each
request covers up to 128 folios of at most 128 KiB each. The host
snapshots the headers, checks the handle and uses `pread` to compare
all bytes against the guest buffers. A live mapping could fault on
concurrent truncation. A short read or mismatch takes the existing
invalidation path. The trial retains the one-second deadline and
invalidates on generation changes.

Restricted comparison to fully resident, page-aligned files from
1 MiB through 1 GiB. On the full-file path, a 1 GiB scan took 66
requests. The linked Zig compiler runtime's `memcmp` compared one byte
per iteration. Its post-idle median was 431.92 ms against 231.52 ms
for stock Wick. A separate single-worker trial using 16-byte vector
comparisons took 205.80 ms against 179.60 ms for stock. Launch rates
were 17,535 and 17,542 MiB/s respectively.

For the final comparison, four host tasks divided each batch into
disjoint spans with separate 128 KiB staging buffers and joined before
replying. The regional kernel also tracked which 16 MiB windows still
needed checking, with one deadline for the whole file. Ran the
[managed refill benchmark](#managed-bind-refills) in table order,
then in reverse. Excluded preliminary runs overlapping a build.

| Engine | After idle ms | Repeat ms | Launch median ms | Launch p95 ms | Launches >100 ms | MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stock Wick | 187.49 | 36.40 | 56.96 | 180.35 | 11 | 14,895 |
| Compare whole file | 117.49 | 39.03 | 52.92 | 87.62 | 2 | 18,183 |
| Compare requested regions | 139.28 | 39.53 | 54.91 | 88.26 | 4 | 17,390 |
| Kiri 0.3.4 HVF | 61.66 | 34.79 | 51.34 | 58.08 | 0 | 19,601 |

Whole-file comparison reduced the post-idle median by 37% and improved
aggregate throughput by 22% within this series. The stock rate here
was below the earlier 18,668 MiB/s. The two whole-file VM medians after
idle were 86.99 and 123.02 ms, while Kiri's were 32.98 and 89.45 ms.
The first pair can include a cold fill because `sha256sum` can bypass
the buffered path. Excluding that pair in each VM gives post-idle
medians of 183.04, 114.05, 136.54 and 39.33 ms in table order.

For a separate partial-read probe, primed and checked every byte of
the 1 GiB file before each pair, paused 1.1 s and timed two 1 MiB
`pread` calls at the same offset. Checked the bytes after each timer.
Used one VM per variant and six offsets including a read crossing the
16 MiB boundary. These medians are exploratory.

| Engine | First 1 MiB ms | Repeat ms |
| --- | ---: | ---: |
| Stock Wick | 30.125 | 0.232 |
| Compare whole file | 75.650 | 0.113 |
| Compare requested regions | 4.732 | 0.828 |
| Kiri 0.3.4 HVF | 0.216 | 0.156 |

Whole-file comparison makes a small read pay for all cached bytes.
Checking only the requested regions avoids most of that work, at
the cost of more handoffs between Linux and the host during a full
scan. The first regional prototype also marked windows beyond EOF
as pending on files smaller than 1 GiB. A subsequent EOF read could
discard the cache. Restricted the mask to the file length in a
separate correctness build.

The [managed bind regression test](../src/wick/harness/generation_binds_test.py)
passed on stock, whole-file and corrected regional builds. Both prototypes
also returned the expected SHA-256 digests after six one-byte changes to a
64 MiB mapped file, shrink, regrowth, restored mtime and replacement.
The whole-file log showed six comparison misses. The corrected regional
log showed four. A missing page can force invalidation before comparison.
The corrected kernel also passed the [folio probe](KERNEL.md#verification-on-apple-silicon).

#### Adaptive verification on sequential reads

December 28, 2026. The next Linux 7.4 prototype checks the requested
16 MiB windows on expiry. Within the same deadline, it checks up to
four windows together when a read starts at the end of the preceding
transfer and the preceding window has been checked. After four checked
windows it can group 16 windows. The position hint comes from
`mm/filemap.c:filemap_read` updating `file->f_ra.prev_pos`. It can add
checks but cannot clear an unchecked bit. The same four-way host ran
all three comparison builds.

Ran adaptive, stock, fixed regions, whole file and Kiri 0.3.4 HVF,
then reversed the order. Each fresh VM used 2 CPUs, 8 GiB and the
same arm64 Alpine image. A static guest probe verified a patterned
1 GiB bind using 1 MiB reads before timing. This primes the cache even
when the guest's checksum utility uses small reads. Keep comparisons
within this series. Each VM ran four post-idle scans after 1.1 s
pauses, each followed by an immediate reread. The CPU column is the
mean change in Wick engine process CPU seconds reported by Mac
`ps` over all eight scans per VM, including the idle periods. The last
two columns pool 120 separate 1 GiB container launches per variant.

| Variant | Idle scan ms | Repeat ms | First 1 MiB after idle ms | CPU s | Launch p95 ms | MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stock Wick | 221.11 | 35.97 | 29.67 | 1.62 | 123.83 | 16,344 |
| Whole file | 120.72 | 36.53 | 67.09 | 1.40 | 87.50 | 18,536 |
| Fixed 16 MiB | 121.45 | 36.27 | 4.51 | 1.20 | 91.82 | 18,612 |
| Adaptive | 104.53 | 36.60 | 1.66 | 1.15 | 90.54 | 17,957 |
| Kiri HVF | 76.32 | 39.09 | 0.20 | — | 53.88 | 19,896 |

The 1 MiB column uses separate verified partial reads at offsets
0, 1023, 15.5 and 700 MiB after a full prime and 1.1 s pause each.
The first read uses the same algorithm on fixed and adaptive builds.
The difference between those columns cannot be assigned to expansion.
Two adjacent short reads can also trigger extra work. Reading at
15 MiB then 16 MiB took a median 2.95 ms for the latter on adaptive.

To isolate the grouping decision, ran a second diagnostic kernel with
one open file and four policies selected by the probe's thread name.
Each of eight rounds tried each policy once in balanced order after
1.1 s pauses. Verified every byte before and after the run and checked
an offset tag per MiB during timing. The final column takes the slowest
1 MiB call in each scan, then the median across the eight scans.

| Policy | Idle scan ms | Repeat ms | Slowest call ms |
| --- | ---: | ---: | ---: |
| Fixed 16 MiB | 147.95 | 38.17 | 3.93 |
| Adaptive through 64 MiB | 122.69 | 36.79 | 8.42 |
| Adaptive through 256 MiB | 99.49 | 35.69 | 15.56 |
| Whole file | 117.71 | 37.72 | 79.00 |

The 256 MiB limit beat fixed regions in seven of eight rounds and
whole-file comparison in five. The larger groups concentrate delays
into fewer calls. A full scan typically paused at offsets 0, 16, 80,
336, 592 and 848 MiB. Fixed regions still led Wick's aggregate launch
throughput in the separate VM comparison.

The [managed regression test](../src/wick/harness/generation_binds_test.py)
now jumps past a group of windows and returns to a skipped location.
Both stock and adaptive passed. In a separate adaptive VM, truncated
the host file to 80 MiB plus 41 bytes after the first four-window
comparison. The next comparison rejected the short range. The guest
returned exactly the shortened length. Two guest readers then completed
64 reads during a test with 32 shrink and regrowth cycles. Both final
SHA-256 checks matched. The readers ran in a single exec because the
second concurrent Docker exec returned HTTP 409.

#### Overlapping verification and guest reads

December 28, 2026. Tested a Linux 7.4 work item per open with one
speculative job permitted across the VM. After 2 MiB, consecutive
reads can schedule checks of the next windows. The worker takes the
inode lock one window at a time. It checks the generation, lease,
deadline and closing flag before comparing and before clearing a
pending bit. A failure leaves the bit for the reader. Close signals
the worker and drains it before FUSE releases the handle. The host
still uses the same four-way comparison. The deadline stays at one
second from the start of validation.

Repeated the balanced 32-pass experiment on one file in one VM.
All background variants check only requested windows on the reader
thread. The limit below is the maximum extra work in a single job.
The slowest call column gives the median of eight per-scan maxima.
The other two latency columns on the right pool all 8,192 individual
1 MiB reads per policy.

| Policy | Idle scan ms | Slowest call ms | Call p99 ms | Calls over 5 ms |
| --- | ---: | ---: | ---: | ---: |
| Synchronous adaptive | 89.46 | 16.44 | 0.285 | 34 |
| Background 16 MiB | 91.46 | 1.90 | 1.247 | 3 |
| Background 64 MiB | 95.99 | 2.61 | 1.159 | 3 |
| Background 256 MiB | 91.76 | 1.88 | 1.208 | 0 |

The guest logged 10,314 entries into the buffered read path while a
worker was active. Overlap removed most long pauses but introduced
many shorter waits. Each background variant beat synchronous scanning
in five of eight rounds. None improved the median scan time.

Ran the 64 MiB background trial, synchronous adaptive, stock Wick and
Kiri 0.3.4 HVF in that order and then reversed it. Used the same M3 Pro,
CPU and memory settings, verification, timing and sample counts as the
[adaptive comparison](#adaptive-verification-on-sequential-reads).

| Variant | Idle scan ms | Repeat ms | First 1 MiB ms | CPU s | Launch p95 ms | MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stock Wick | 223.79 | 38.91 | 19.04 | 1.57 | 158.39 | 16,362 |
| Synchronous adaptive | 101.71 | 35.75 | 1.55 | 1.55 | 55.63 | 18,762 |
| Background 64 MiB | 95.87 | 35.87 | 1.58 | 1.64 | 89.84 | 16,967 |
| Kiri HVF | 77.18 | 39.64 | 0.20 | — | 53.27 | 20,056 |

Host speed varied. Synchronous post-idle medians were 189.61 and
78.66 ms across the two VMs. The background medians were 95.87 and
97.27 ms. Background launch throughput was lower in both run orders.

An edited region triggered repeated failed comparisons. The second
build stopped speculating on that open file for the remainder of the
current deadline after a failed comparison. It also limited each job
to one window. On the same mapped-edit fixture, 31 jobs stopped early
in the first build and two in the second. Both returned correct data.
The two changes were tested together.

In another 32-pass rotation, the synchronous median was 135.92 ms.
Unbound, submitting-vCPU and peer-vCPU workers took 133.85, 135.03
and 131.75 ms respectively. Placement at submission does not guarantee
that the reader stays on that CPU. No placement showed a large advantage.

The first background build passed the extended mapped-read test and
the folio probe. A reader kept its file open after reading 32 MiB.
On truncation to 80 MiB plus 41 bytes the next transfer returned
exactly 48 MiB plus 41 bytes. Two readers completed 64 reads across
32 shrink and regrowth cycles, followed by two matching full digests.
Three early closes found the worker active. The VM shut down cleanly
with a running reader container. The test did not establish that a
comparison was outstanding at the exact instant shutdown began.

Keep the runtime unchanged. The synchronous adaptive build remains
the stronger experimental choice for launch throughput. Before any
deployment, test revocation with work in flight and page replacement
under memory pressure.

#### Comparing against a live Mac mapping

December 28, 2026. Tested a direct comparison between cached guest
folios and one read-only shared file mapping per export, capped at
1 GiB. The experimental host uses the same Linux 7.4 adaptive kernel
and one-second deadline as the synchronous `pread` trial. It checks
file size before and after dispatch and drops the mapping when the
descriptor is retired, evicted or reset. Every job joins before the
reply. A mismatch or guarded fault fails verification.

On the Mac alone, four workers checked a 1 GiB file in 16 MiB
requests. Median time over twelve passes was 35.15 ms for `pread`
and comparison, 36.95 ms for mapping and unmapping each request and
20.48 ms for an already resident mapping. Only reuse saved time.

Ran mapped, adaptive, stock and Kiri 0.3.4 HVF, then reversed order.
Used the [adaptive test procedure](#adaptive-verification-on-sequential-reads)
on the same M3 Pro with two CPUs and 8 GiB per VM. Each row pools
eight pairs of 1 GiB scans, eight partial reads and 120 separate
launches. CPU seconds cover four scan pairs per VM including sleeps.

| Variant | Idle scan ms | Repeat ms | First 1 MiB ms | CPU s | Launch p95 ms | MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Stock Wick | 174.69 | 35.53 | 26.22 | 1.385 | 126.06 | 16,389 |
| Adaptive with pread | 129.01 | 36.63 | 3.88 | 1.380 | 55.93 | 19,260 |
| Adaptive with mapping | 107.86 | 34.67 | 3.08 | 1.125 | 56.47 | 19,328 |
| Kiri HVF | 65.91 | 34.77 | 0.07 | — | 52.29 | 20,094 |

Both mapped VMs created one mapping and used it for 666 requests
without a fallback or fault. The launch throughput difference between
the adaptive builds changed sign with run order. Kiri's two idle
medians were 33.53 and 80.32 ms. Cache state after idle is unknown.

In a separate VM, held one file open and rotated four methods in
balanced order. The first mapped pass lacked a complete comparison
marker in the initial trial. Repeated the experiment with a four-pass
warmup. The first mapped pass again lacked that marker. All 32 timed
passes confirmed exactly 1 GiB compared each. Host time sums the
comparison calls including dispatch and join. Each method ran once per
round. The last column counts faster idle scans than four-way `pread`.

| Method | Host ms | Idle scan ms | Repeat ms | Wins out of 8 |
| --- | ---: | ---: | ---: | ---: |
| Four-way pread | 43.72 | 95.81 | 34.10 | — |
| One mapped job | 34.63 | 78.26 | 34.88 | 6 |
| Two mapped jobs | 34.54 | 104.46 | 34.82 | 7 |
| Four mapped jobs | 24.73 | 74.02 | 34.92 | 8 |

On macOS 27.2, a separate vnode probe saw `NOTE_ATTRIB` on all three
read-only shared mappings and all three private mappings. The same
watch stayed quiet on `pread`, loads and unmap. Wick treats this
event as a possible edit. A second prototype created the mapping
before registering the watch and retained every event thereafter.
In a separate four-VM comparison, this build and its paired `pread`
control took 109.84 and 113.41 ms after idle, respectively. Launch
throughput was 18,817 and 19,003 MiB/s. The earlier mapping's two
idle medians were 120.69 and 67.89 ms. The small pooled advantage
did not hold in both orders.

The standalone fault test caught 256 truncation faults. During
two-reader shrink and regrowth tests, three of four runs of the
original mapped build logged RCU stalls. One stack showed a CPU
waiting in `fuse_chan_send_bg` during readahead and its peer in
`do_idle`. The cause remains unresolved. Two matched runs each of
the `pread` and earlier-mapping builds showed no stalls. Both
earlier-mapping runs returned exactly 48 MiB plus 41 bytes after
shortening an open file at 32 MiB to 80 MiB plus 41 bytes. In one
run four workers reported faults, verification failed and the final
two digests matched after 32 shrink and regrowth cycles.

Keep this experimental. The diagnostic engine disables Zig's crash
handler and changes the process-wide SIGBUS disposition. A size check
can also miss shrink and regrowth between samples. The measurements
support pursuing a safer comparison mechanism. They do not establish
snapshot consistency or a reliable launch throughput improvement.

#### Host edit visibility during bind reads

On the same Mac, Kiri 0.3.4 HVF returned the original digest after
six mapped edits in a separate 64 MiB test. The mapped Wick prototype
observed each edit. Added a [repeatable freshness probe](../src/wick/harness/managed_bench.py)
and ran stock Wick, Kiri HVF and the earlier-mapping build, then
reversed order. The second run added the final close check. Each guest
used one container and reopened the file for each SHA-256 check,
reading it in 1 MiB chunks. The host dirtied both pages before priming
and edited them again while holding the file open.

| Host action before guest check | Stock Wick | Earlier mapping | Kiri HVF |
| --- | --- | --- | --- |
| Prime 64 MiB | Current | Current | Current |
| Change first byte, wait 1.1 s | Current | Current | Prime digest |
| Change last byte, wait 1.1 s | Current | Current | Prime digest |
| Wait another 5 s | Current | Current | Prime digest |
| Flush mapping, wait 1.1 s | Current | Current | Prime digest |
| Unmap, wait 1.1 s | Current | Current | Current |
| Write four bytes at 32 MiB, wait 1.1 s | Current | Current | Pre-write digest |
| Close writer, wait 1.1 s | Current | Current | Current |

The shared steps agreed in both orders. These results establish
different edit visibility on this workload. They do not identify
Kiri's cache policy or how much of the timing gap it explains.
Keep freshness results alongside throughput. The probe records
expected and observed digests for every step and exits unsuccessfully
on any mismatch. Wick storage checks also reject guest RCU stalls.

In a separate follow-up, the synchronous adaptive `pread` build
matched the host and stock Wick at all eight steps, including close.
The expanded managed bind test passed with 528 validation requests
and three resumes, including the partial-page truncation and regrowth
checks. The buffered folio probe passed as well. These tests used
the experimental Linux 7.4 Image with SHA-256 prefix `0374bdd52d6f`.
The local `zig-out/revalidate/adaptive-study.zip` contains the paired
`adaptive-kernel.patch` and `parallel-host.patch`. The follow-up samples
are in `zig-out/revalidate/close-adaptive.jsonl`.

```sh
out=$(mktemp -d)
probe=src/wick/harness/managed_bench.py
python3 -B "$probe" "$out/wick.jsonl" --bind-freshness --wick zig-out/bin/wick
python3 -B "$probe" "$out/kiri.jsonl" --bind-freshness --kiri-hvf
```

Local patches, filtered logs, raw measurements and analysis scripts
are in `zig-out/revalidate/mapped-study.zip`.

#### Adaptive verification enabled by default

December 28, 2026. Compared the previous managed build at `79aec22`
(stream Image `ff894d61ed5c`) with the regular ReleaseSafe runtime
using Image `f65c315bf863`. Ran previous, adaptive, adaptive, previous
on the M3 Pro with 2 vCPUs and 8 GiB. No cache options were supplied.
Each adaptive VM reported 726 successful comparisons on unchanged
data. The host used synchronous four-way `pread` with the original
one-second deadline. Neither live file mapping nor background
verification is enabled.

Used the [same guest probe](#adaptive-verification-on-sequential-reads)
with four verified scan pairs and four partial reads per VM after
1.1 s pauses. Each launch figure covers 120 complete 1 GiB transfers
across two VMs. CPU seconds are per VM over all four scan pairs.

| Managed build | Idle scan ms | Repeat ms | First 1 MiB ms | CPU s | Launch p95 ms | MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Previous | 218.63 | 36.91 | 28.21 | 1.615 | 126.67 | 16,831 |
| Adaptive default | 129.11 | 39.70 | 3.13 | 1.370 | 66.88 | 18,545 |

Post-idle scans and aggregate launch throughput improved in both
orders. Immediate repeats were slower in the pooled sample. Sequential
expansion can also do extra work on short reads. In the partial probe,
reading at 16 MiB just after reading at 15 MiB took 7.10 ms compared
with 0.31 ms previously. Raw samples, scripts and per-VM results are
under `zig-out/adaptive-default/`, with pooled rows in `sweep/stats.csv`.

The default passed all eight [host visibility checks](#host-edit-visibility-during-bind-reads)
and the managed bind regression with both normal and constrained
memory. In two further VMs an open reader consumed 32 MiB before
truncation to 80 MiB plus 41 bytes. Both returned exactly 48 MiB
plus 41 bytes more. In each VM two readers completed 64 reads during
32 shrink and regrowth cycles and both final digests matched. Neither
guest reported an RCU stall. These checks cover visibility after
expiry and stable reads after concurrent edits. They do not guarantee
a snapshot during a write.

### Refresh locally

Run `task benchmarks` on Apple Silicon with the managed Wick build prerequisites,
Docker CLI, docker-buildx, Colima, Kiri and iperf3 on PATH. The task creates
a disposable Colima profile and separate temporary homes for Wick and Kiri.
It starts a dedicated Kiri daemon with `KIRI_VMM=hvf`, `KIRI_CPUS=2` and
`KIRI_MEMORY_MIB=8192`, then checks the daemon log for HVF. It leaves the
default Colima profile, Docker context and regular Kiri daemon alone.

New HVF runs use `mke2fs` from e2fsprogs to format a fresh sparse 16 GiB
ext4 image inside the temporary home. This differs from historical runs with
Kiri’s 64 GiB template and can affect storage performance. Kiri 0.3.4 can
still report a 64 GB limit. The harness checks the file size after startup.
The temporary home is removed after the run.

The task retains local raw logs under `zig-out`, collects the numeric samples
and updates both Markdown tables, Pages and the downloadable CSV. Check failed
workloads in the logs before committing. Use `task benchmarks:render` to
regenerate the outputs from checked-in samples without starting any VM.

## Docker performance parity

[Harness](../src/wick/harness/parity_bench.py) based on [kiri-bench 1.1.0, lines 265–549](https://github.com/libracoder/kiri-bench/blob/a4e471cfe584f8aaaf5ba0166d7a00c21835a12a/kiri_bench.py#L265-L549).
Original baseline on M3 Pro, Docker CLI 29.10.2, Linux ARM64 Alpine manifest
`sha256:ca854714302d4ae20c984954864dd1e314230ddbf2164d78300429d975f9c306`.
One engine at a time. Kiri 0.3.2 Linux 6.18.58 and Wick ReleaseSafe
Linux 6.12.121-wisp both used two vCPUs and 8 GiB configured RAM for
the main comparison. Kiri uses dynamic ballooning. Wick maps demand-paged
RAM and verifies the online CPU count. The earlier small Wick profile
(one vCPU, 256 MiB) is retained to show sensitivity to sizing. That
profile cannot hold a 1 GiB file in guest memory. Writes include fsync,
subject to each backend's durability semantics.

Median / slow tail (p95 latency or p05 throughput, nearest rank).
Three warmups, 30 samples for run, exec and both API rows, five elsewhere.
The five-sample tail is the worst observation.

### Warm pull request buffering

December 18, 2026. M3 Pro, Docker CLI 29.10.2, Alpine latest, two vCPUs
and 8 GiB per engine. Wick used ReleaseSafe with the generation image.
One engine ran at a time. Prime outside timing, then run three warmups
and five samples of `docker pull -q alpine`. Network and CLI startup
vary between runs. The [full comparison](#full-comparison-after-density-and-stream-optimizations)
predates this change.

| Engine | Median ms | Worst ms |
| --- | ---: | ---: |
| Wick 1 KiB | 197.5 | 245.7 |
| Wick 10 KiB | 127.2 | 129.4 |
| Kiri 0.3.3 | 208.0 | 225.1 |
| Wick 1 KiB repeat | 193.0 | 333.2 |
| Wick 10 KiB repeat | 130.2 | 131.5 |
| Wick 10 KiB final build | 201.8 | 253.0 |
| Wick 1 KiB third run | 213.4 | 218.7 |
| Wick 10 KiB final build repeat | 116.5 | 239.7 |

Across all timed samples, Wick fell from 198.1 ms (15 pulls) to
128.8 ms (20 pulls). The first final-build run saw 139–176 ms of
registry time on the five timed pulls. Its repeat saw 85–89 ms.
Kiri ran once, so avoid generalizing its five samples to other networks.

Zig 0.17.0 `std/http/Client.zig` defaults to 1 KiB of request buffering.
Wick now reserves the maximum 8 KiB token plus 2 KiB for the request
line and headers so the request fits before `sendBodiless` flushes.
This costs 9 KiB more per connection. The timing improvement is consistent
with removing a network round trip. Packet timing was not measured.

On the 130.2 ms repeat, timed registry checks took 85–87 ms and local
work took 9–11 ms. The latter includes verification and atomic reference
publication. All eight repeats received 304. A separate same-size byte
change to a cached layer caused CorruptCache, left the reference intact
and allowed recovery after restoring the byte. Keep [conditional GET](#warm-pull).
On a separate pooled HTTPS connection conditional GET and HEAD took
89.3 and 88.6 ms respectively across six requests each.

Use the [matrix setup](#reproduce) with fresh output paths and an idle Kiri.
The Wick check requires conditional hits and reused authorization on
every repeat. Both checks require stable CLI output.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel-generation/Image --pull-warm "$work/wick-pull.jsonl" "$work/seed.ext4"
kiri engine start
python3 -B src/wick/harness/parity_bench.py kiri-pull "$HOME/.kiri/run/docker.sock" "$work/kiri-pull.jsonl"
kiri engine stop
```

### Writable bind default

December 18, 2026. On the same M3 Pro, two vCPUs, 8 GiB and ReleaseSafe,
the serial matrix used the paired generation image with ordinary
`project-rw`. The guest wrote a 1 GiB file, then read it in eight separate
container launches including three warmups. Host counters recorded
1 GiB total read traffic, one fill, seven retained opens and 8,200 demand
checks. Guest writes still went through direct handles.

| Matrix workload, MiB/s | Stock direct median / min | Paired default median / min |
| --- | ---: | ---: |
| Writable bind read | 5797 / 5569 | 18365 / 18160 |
| Writable bind write | 2092 / 1800 | 1876 / 528 |

These are separate runs. The [earlier matrix](#full-comparison-after-density-and-stream-optimizations)
measured Kiri at 17,962 MiB/s on reads. Do not infer a lead from that
small difference. The large write tail needs a repeat on an idle host.
The warm read row omits cold fills and the periodic one-second expiry.

The writable probe passed held guest write and truncate, sequential
read-only → writable → read-only grants, denied append, host overwrite
with restored timestamps, host truncate, rename and reopen. A dirty
mapped store was stale immediately and fresh at the 1.1 s recheck.
The final verification run overlapped other VM work. It measured 3,564
MiB/s warm, 12,582 MiB/s sustained and 4,913 MiB/s across 60 launches.
Earlier runs of that same timing phase reached 17,940–18,281 MiB/s
warm and 13,737–14,511 across 60 launches. Those runs stopped later in
the correctness harness before the serial output and marker fixes.
Keep the warm matrix number separate from throughput under load.

Use the [matrix setup](#reproduce) and run this additional check with a
fresh output path. It uses a host-created file for the read and refill
series, then exercises writes on the same export. The check requires
generation and traffic counters, including actual reuse across launches.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel-generation/Image --bind-writable "$work/writable.jsonl" "$work/seed.ext4"
```

### Full comparison after density and stream optimizations

December 18, 2026. Wick `51061ee` ReleaseSafe ran first, then Kiri 0.3.3.
Both used Docker CLI 29.10.2 on the same M3 Pro with two vCPUs and 8 GiB
configured per VM. Kiri uses dynamic ballooning. Wick ran the stock
6.12.121-wisp guest for serial and NAT workloads and the streaming kernel
for the 20-slot pool. All three Wick boots reported two CPUs and 8192 MiB.
Verified the Linux ARM64 manifests in Kiri's Docker Hub indexes against
the Wick store for Alpine `b5ac4df5e996`, nginx `a8fb18930226` and
iperf3 `ca9a67845f80`. The [matrix](#reproduce) uses direct live binds
and the stock CLI. Samples include three warmups followed by 30 timed
runs for CLI run, CLI exec and both API rows, five for each other row.

| Workload | Unit | Kiri median / slow tail | Wick median / slow tail | Wick speed / Kiri |
| --- | --- | ---: | ---: | ---: |
| cli.run | ms | 19.861 / 20.583 | 18.188 / 22.491 | 1.092× |
| cli.build | ms | 475.115 / 595.785 | unsupported | — |
| cli.pull.warm | ms | 169.186 / 175.108 | 206.202 / 219.286 | 0.820× |
| storage.bind.write | MiB/s | 1522.676 / 1010.707 | 2092.457 / 1800.411 | 1.374× |
| storage.bind.read | MiB/s | 17961.538 / 16729.919 | 5796.935 / 5569.151 | 0.323× |
| storage.volume.write | MiB/s | 1753.408 / 1165.071 | 1940.359 / 1511.634 | 1.107× |
| storage.volume.read | MiB/s | 18970.428 / 16046.562 | 20000.700 / 19677.928 | 1.054× |
| cli.exec | ms | 17.780 / 18.551 | 16.627 / 20.447 | 1.069× |
| api.lifecycle | ms | 2.411 / 2.912 | 1.281 / 1.494 | 1.882× |
| api.exec | ms | 0.560 / 0.642 | 0.581 / 0.742 | 0.964× |
| resources.density | containers/s | 20.987 / 20.468 | 41.970 / 40.857 | 2.000× |
| cli.parallel | containers/s | 130.059 / 127.791 | 141.369 / 108.266 | 1.087× |
| cli.stdout | MiB/s | 288.181 / 189.653 | 309.548 / 306.839 | 1.074× |
| cli.stdin | MiB/s | 141.457 / 140.328 | 150.007 / 148.785 | 1.060× |
| network.iperf.single | Gbit/s | 1.513 / 1.448 | 7.363 / 7.343 | 4.866× |
| network.iperf.parallel | Gbit/s | 2.494 / 2.349 | 7.506 / 5.160 | 3.010× |
| network.http.connections | requests/s | 1736.180 / 1234.315 | failed | — |

Wick led 12 of 15 shared medians and 9 of 15 slow tails.

- Density reached 42.0 versus 21.0 containers/s. Of the 20-container
  batch, median stats took 123 ms on Wick and 522 ms on Kiri. Starting
  the containers took 333 and 401 ms respectively. Each phase is an
  independent median. The engines sample counters over different intervals.
- CLI run, exec and four simultaneous launches led at the median but
  trailed in the slow tail. API exec differed by only 21 µs. Total API
  lifecycle includes the wait for exit, since start acknowledgements differ.
- Writable bind reads (`project-rw`) remain the largest gap at 3.10× in
  Kiri's favor. Wick uses direct reads here. The file stays unchanged
  during timing. See the [read-only recheck](#automatic-read-only-cache-recheck)
  for the automatic cache and separate host edit probes.
- BuildKit is unsupported on Wick. Stock nginx exited with permission
  denied creating `/var/cache/nginx/client_temp` under UID 65534.
  Neither row contributes to the shared comparisons.
- The Kiri iperf3 results dropped markedly from December 17. All eight
  single-stream trials including warmups were between 1.45 and 1.57
  Gbit/s with zero reported retransmissions. Excluding both iperf3
  rows, Wick led 10 of 13 shared medians and 7 of 13 slow tails.
  A network-only Kiri repeat after a fresh boot with the BuildKit
  container stopped gave 4.622 / 4.589 Gbit/s for one stream and
  7.079 / 6.937 for four. Wick led both repeat medians but lost the
  four-stream tail. This does not isolate the cause of the variation.

### Automatic read-only cache recheck

December 18, 2026. Same machine and VM sizing as above, one VM per
engine using the [balanced workload](#balanced-read-only-binds). Wick
used the generation-aware kernel in serial mode with a read-only export
(`project-ro`). Host writers used ordinary file operations. No publication
step was required. The matrix uses a guest-written file on a writable
bind. This run reads a host-prepared file, so the two workloads cannot
isolate the effect of caching alone.

| MiB/s | First | Warm median | Warm minimum | After edit |
| --- | ---: | ---: | ---: | ---: |
| Wick | 3524 | 15875 | 3933 | 4305 |
| Kiri | 5004 | 18931 | 18637 | 4222 |

On a held descriptor, Wick saw a host pwrite with restored timestamps
immediately. A store through an already-dirty host mapping returned stale
bytes on the first guest read and fresh bytes at the 1.1 s recheck.
The balanced harness accepts this delay on Wick. Strict coherence fails.
Kiri returned stale bytes at both observations in both bulk probes and
failed the visibility checks. These probes exercise read-only binds only.

### Full comparison after image compatibility

December 17, 2026. Wick `a060bba` ReleaseSafe ran first, then Kiri 0.3.3.
Apple M3 Pro, Docker CLI 29.10.2, two vCPUs and 8 GiB configured per VM.
Wick used Linux 6.12.121-wisp with the stock kernel for serial and NAT
workloads and the streaming kernel for the 20-slot pool. Kiri used
Linux 6.18-kiri with dynamic ballooning. Verified the Linux ARM64
manifests in Kiri's registry indexes against the Wick store for Alpine
`b5ac4df5e996`, nginx `a8fb18930226` and iperf3 `ca9a67845f80`.
The live bind uses ordinary direct reads. The cooperative cache and
native Wick CLI are outside this [Docker comparison](#reproduce).

Wick led 8 of 15 shared medians and 6 of 15 slow tails. Kiri completed
all 17 workloads. Cells show median / slow tail. The last column gives
Wick speed divided by Kiri speed using medians. Higher than one favors
Wick. Small differences are descriptive for this run.

| Workload | Unit | Kiri | Wick | Ratio |
| --- | --- | ---: | ---: | ---: |
| cli.run | ms | 22.185 / 29.253 | 17.316 / 20.012 | 1.281× |
| cli.build | ms | 450.328 / 544.981 | unsupported | — |
| cli.pull.warm | ms | 170.788 / 176.831 | 201.382 / 240.923 | 0.848× |
| storage.bind.write | MiB/s | 1466.341 / 1300.591 | 1994.609 / 1512.271 | 1.360× |
| storage.bind.read | MiB/s | 16130.387 / 15031.009 | 5755.924 / 5358.455 | 0.357× |
| storage.volume.write | MiB/s | 1773.036 / 1108.959 | 1472.614 / 1363.641 | 0.831× |
| storage.volume.read | MiB/s | 18478.974 / 18248.457 | 19827.862 / 17914.143 | 1.073× |
| cli.exec | ms | 17.495 / 18.965 | 16.943 / 21.305 | 1.033× |
| api.lifecycle | ms | 3.781 / 5.006 | 1.549 / 2.513 | 2.441× |
| api.exec | ms | 0.776 / 1.141 | 0.608 / 0.754 | 1.277× |
| resources.density | containers/s | 19.973 / 19.565 | 13.791 / 13.757 | 0.691× |
| cli.parallel | containers/s | 121.117 / 114.639 | 106.197 / 100.358 | 0.877× |
| cli.stdout | MiB/s | 265.965 / 242.307 | 240.182 / 234.868 | 0.903× |
| cli.stdin | MiB/s | 134.723 / 134.345 | 129.467 / 121.637 | 0.961× |
| network.iperf.single | Gbit/s | 4.494 / 4.310 | 6.671 / 6.194 | 1.485× |
| network.iperf.parallel | Gbit/s | 6.514 / 6.472 | 6.892 / 4.482 | 1.058× |
| network.http.connections | requests/s | 1912.284 / 1823.554 | failed | — |

- The lifecycle result includes create, start, wait and remove. Median
  start was 92 µs on Wick and 1,885 µs on Kiri. Wait went the other way
  at 951 and 285 µs. Compare total time because the engines acknowledge
  start at different points in the lifecycle.
- Live bind reads remain the largest ratio gap at 2.80× in Kiri's favor.
  The 20-container density test includes stats and cleanup. Wick handled
  31% fewer containers per second. CLI exec and volume reads favored
  Wick at the median and Kiri in the slow tail.
- Both iperf rows use the complete Wick network repeat. The first
  single-stream median was 7.030 Gbit/s, then the four-stream client
  exited with status 1 during the last warmup. The cause is unknown.
  The repeat and Kiri used the same iperf3 3.22.1 launcher with JSON
  capture. Rates come from the receiver.
- Wick has no BuildKit endpoint. Stock nginx exited with permission
  denied creating /var/cache/nginx/client_temp on both runs. Keep
  the custom [HTTP check](DETACHED.md#docker-hub-image-compatibility)
  separate from this row.

### Network after Docker Hub namespace support

The [image compatibility check](DETACHED.md#docker-hub-image-compatibility)
unblocked the two iperf rows. Reran only the [nat command](#reproduce)
on Apple Silicon with the stock pinned kernel, ReleaseSafe, two vCPUs,
8 GiB, Docker CLI 29.10.2, host iperf3 3.22.1 on PATH and ARM64
networkstatic/iperf3 manifest ca9a67845f80. Five 5-second samples after
three warmups, one disposable Wick VM, no simultaneous Kiri run.

| Workload | Median Gbit/s | Slowest Gbit/s |
| --- | ---: | ---: |
| Single stream | 7.510 | 7.435 |
| Four streams | 6.924 | 3.210 |

The four-stream tail warrants a repeat before drawing conclusions.
The default nginx:alpine pull succeeded. The service exited with code 1
creating /var/cache/nginx/client_temp under UID 65534. Keep this row
failed. The separate loopback HTTP check changes the configuration and
does not supply a comparable throughput measurement.

### ARM64 attach throughput

Baseline `3399ad8` and the optimized build used the same M3 Pro, two
vCPUs, 8 GiB, 20 slots, ReleaseSafe, streaming kernel, Docker 29.10.2
and Alpine `b5ac4df5e996`. Each entry is the median of five runs after
three warmups in MiB/s. CLI rows use the unchanged 200 MiB pair matrix.
Direct API rows use 64 MiB per direction, including container lifecycle.
Concurrent rates sum both directions over the elapsed time until both exit.

| Workload | Baseline | Optimized | Optimized repeat |
| --- | ---: | ---: | ---: |
| CLI stdout, head | 247.2 | 332.7 | 314.2 |
| CLI stdin, wc | 138.0 | 149.8 | 149.0 |
| API stdout, head | 248.5 | 300.3 | 296.4 |
| API stdout, dd | 773.5 | 1327.0 | 1192.1 |
| API stdin, wc | 247.4 | 249.8 | 261.5 |
| API stdin, cat to /dev/null | 772.0 | 1205.0 | 1334.1 |
| Concurrent dd and wc | 474.1 | 449.4 | 440.5 |

A subsequent matched pair added two simultaneous bulk transfers. Aggregate
dd plus cat rose from 879.7 to 1,345.3 MiB/s and median VM CPU time fell
from 180 to 129 ms. The mixed dd plus wc regression reproduced at 491.6
versus 452.8 MiB/s, with CPU time rising from 387 to 447 ms. Both mixed
runs required 512 stdout transfers and 514 stdin and result exchanges per
typical sample. Profile guest scheduling and pipe contention under mixed
load before changing the shared-memory protocol.

Use the [pair command](#reproduce) with `--stream-bench /absolute/out.jsonl`
in place of `--parity pair FILE`. The harness records wall time and VM
process CPU time via macOS `proc_pid_rusage`. Each run checks stream
framing, exit code and byte counts for head, dd and wc. The cat sink
checks successful writes, EOF and a completion marker. Use `--streams`
for byte equality, including an independent SHA-256 check on a random
4 MiB plus 8,193 byte output, terminal handling and backpressure.

The [guest batching and copy changes](DETACHED.md#streaming-and-terminals)
reduce small-write overhead and double the aligned transfer width. The
median number of attach requests for CLI stdin fell from 17,219 to
10,903 and 11,017. A separate worker read-ahead experiment added a
per-stream buffer and showed little benefit for the CLI. It was dropped.
Guest-only controls reached about 390–400 MiB/s for head to /dev/null
and 236–242 MiB/s for dd piped into wc. The CLI matrix measures real
program costs as well as transport. A larger ring alone cannot remove
those costs. Kiri was not rerun for this pass.

### Pooled stdin and stdout

The [streaming pool](DETACHED.md#streaming-and-terminals) ran both
200 MiB CLI workloads with Docker 29.10.2, Alpine manifest `b5ac4df5e996`,
ReleaseSafe, M3 Pro, two vCPUs, 8 GiB and the pinned Linux 6.12.121
UIO build. The harness discards stdout and checks the guest byte count
for stdin. The separate `--streams` check verifies random bytes in both
directions, stream separation, concurrent use, PTYs and backpressure.
Kiri values are historical from the comparison below.

Each cell shows median / slow tail in MiB/s.

| CLI workload | Wick first run | Wick repeat | Kiri 0.3.3 |
| --- | ---: | ---: | ---: |
| stdout | 252.026 / 247.657 | 261.623 / 258.757 | 294.055 / 291.849 |
| stdin | 147.273 / 143.786 | 144.790 / 144.352 | 144.073 / 143.655 |

Increasing the window alone left stdout near 40 MiB/s. The guest
published over 110,000 small packets per 200 MiB. Bounded batching
for output-only pipes reduced that to about 1,600. Interactive input
and PTYs bypass this wait. Coalescing bursts from the Docker socket
raised stdin from 119.5 to 147.3 MiB/s in successive runs.

### Four concurrent attached runs

The [pair parity command](#reproduce) now includes `cli.parallel` in
the 20-slot pool. Each sample launches four Docker CLI processes together
with `docker run --rm --network none alpine true` and waits for all four.
The image is warm. Single attached runs stay in the serial VM. The
comparison tool also accepts older files with the unsupported row in
`serve` and prefers a new `pair` result when both are present.

With the same configuration as the density test below, Wick measured
**92.940 / 89.188 containers/s** and **118.552 / 94.998** on repeat.
Both runs completed all three warmups and five measured batches.
The [previous Kiri 0.3.3 comparison](#comparison-after-snapshot-discovery)
measured **163.703 / 149.449**. Kiri was not rerun. The separate
[four-slot overlap test](DETACHED.md#attached-runs-in-a-service-pool)
checks that all four commands can make progress before any exits.

### Thousand-container capacity

Use the same [capacity harness](#idle-service-capacity) with
`--capacity 1000 /absolute/output.jsonl`. This keeps a single 1,000-slot
VM for the whole run. Stats requests are grouped in batches of up to
128, with one verified row per running ID. Use `--capacity-burst 500 FILE`
to issue a single Docker stats command at saturation. Both modes check
overflow, replacement, stale ID rejection, and teardown. The harness
also checks private files through staged exec in slots 128 apart.

Apple Silicon M3 Pro, ReleaseSafe, two vCPUs, 8 GiB, streaming guest
kernel, shared Alpine image and no container networking. CPU is a
two-second observation of the VM process in units of one core. Exec times
cover the two API calls to create and start `true` in the last slot.
The separate exit inspection must succeed. Launch timings in JSONL cover
dispatch and can precede application readiness.

| Running | Physical footprint MiB | Idle CPU % | API exec median ms |
| ---: | ---: | ---: | ---: |
| 0 | 297.9 | 0.0453 | — |
| 1 | 325.4 | 0.0589 | 0.877 |
| 128 | 373.1 | 0.0426 | 1.405 |
| 256 | 425.4 | 0.0213 | 1.725 |
| 500 | 542.9 | 0.0166 | 0.960 |
| 750 | 671.1 | 0.0241 | 1.970 |
| 1000 | 813.9 | 0.0353 | 1.876 |

The VM footprint grew by about 0.49 MiB per sleeper from 1 to 1,000.
The empty VM already includes configured capacity. These measurements
do not predict memory for distinct images or actively working containers.
A repeat with the cross-bank private-file check reached 816.5 MiB, 0.064%
idle CPU and 1.548 ms median API exec at 1,000. The separate 20-container
parity benchmark measured 40.740 containers/s, compared with 41.195 in
the previous run. These runs measure capacity and show no throughput gain.

The Mac reported `kern.ipc.somaxconn=128`. Early all-at-once Docker stats
runs lost connections at both 500 and 1,000 while the VM stayed responsive.
Draining the nonblocking listener before dispatching ready clients allowed
both a 500-container burst and a 1,000-container burst to complete without
changing host socket settings. Each passed once on the final build. These
checks cannot guarantee arbitrary bursts will fit the kernel backlog.

### Idle service capacity

Use the [pair parity command](#reproduce) with
`--capacity 128 /absolute/output.jsonl` replacing `--parity pair FILE`.
The test boots a disposable VM, pulls Alpine, and starts network-disabled
`sleep 3600` containers sequentially through the Docker API. Each checkpoint
checks inventory and executes `true` in the last container. At capacity it
also checks all stats rows, HTTP 409 on overflow, replacement with a new
identity, HTTP 404 for the retired identity and empty inventory after cleanup.

Apple Silicon M3 Pro, ReleaseSafe, streaming kernel, two vCPUs, 8 GiB.
Each row uses macOS `proc_pid_rusage` for the whole VM process. CPU is
the change in user and system time over two idle seconds as a percentage
of one core. Exec is the median of 21 API create and start pairs with
exit status checked outside the timer. JSONL retains individual timings.

| Running | RSS MiB | Physical footprint MiB | Idle CPU % | API exec ms |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 260.0 | 253.8 | 0.0291 | — |
| 1 | 287.5 | 281.3 | 0.0467 | 1.468 |
| 10 | 291.8 | 285.6 | 0.0455 | 1.602 |
| 32 | 299.9 | 293.8 | 0.0482 | 1.638 |
| 64 | 312.4 | 306.3 | 0.0356 | 1.558 |
| 100 | 328.2 | 322.0 | 0.0500 | 1.697 |
| 128 | 339.2 | 333.1 | 0.0306 | 1.580 |

With 32 configured slots and 32 sleepers, physical footprint was 287.1 MiB
on `f7a313e` and 287.4 MiB with the larger pool support. The 20-container
parity run reached 41.195 containers/s. The short idle samples and varying
exec timings do not establish a speedup. Shared image pages, guest caches
and runtime allocations all contribute to the footprint. Active services,
independent images and heavy concurrent execs need separate measurements.

### Density after reducing stats latency

Use the [pair parity command](#reproduce). The baseline used Wick
`d06e579` with the same phase instrumentation. Each run used a fresh
20-slot VM, ReleaseSafe, the streaming guest kernel, two vCPUs, 8 GiB,
Docker CLI 29.10.2 and Alpine `b5ac4df5e996`. Each returned 160 stats
rows over three warmups and five measured batches. The timed phases
are independent medians in ms. Rates cover the entire 20-container
batch including validation and cleanup.

| Sampling interval | Start 20 | Stats | Remove 20 | Containers/s median / slow tail |
| --- | ---: | ---: | ---: | ---: |
| 1 s | 375.01 | 1029.13 | 44.38 | 13.809 / 13.752 |
| 100 ms | 332.29 | 122.03 | 19.39 | 42.016 / 40.269 |
| 100 ms repeat | 340.75 | 124.00 | 25.61 | 40.839 / 40.285 |

The [stats change](DETACHED.md#service-statistics) saves about 905 ms
in the stats command. Startup and removal varied separately. This test
measures batch throughput at fixed concurrency. The pool limit at the time was
32. Earlier Kiri results used that engine's own sampling policy.

The live `--pair` check runs a busy loop with a half-CPU quota. It
brackets each two-sample request with one-shot cumulative counters and
measures the outer interval with the client's monotonic clock. The
reported percentages were within 1.8 percentage points of the outer
measurements across nine observations in three VMs. One first reading
reached 98.97% with 98.68% over the outer interval. Subsequent readings
ranged from 46.70% to 49.81%. These short windows show startup bursts
that a one-second sample smooths out. The test checks counter ordering
and positive capacity and records load-dependent percentages.

The later DNS check intermittently failed with `bad address gamma:8080`
after replacing alpha. It reproduced with the pre-change binary as well.
The stats checks had completed successfully on those runs.

### Density with pooled service statistics

December 16, 2026. Wick ReleaseSafe on the M3 Pro, two vCPUs and 8 GiB,
Linux 6.12.121-wisp, Docker CLI 29.10.2, Alpine manifest `b5ac4df5e996`.
The [pair parity command](#reproduce) boots 20 slots for all pooled
rows. The separate `--pair` integration test still uses two.

Wick measured **14.536 / 14.368 containers/s** and **14.237 / 14.129**
on a repeat. Kiri 0.3.3 previously measured **19.967 / 19.772** below.
Kiri was not rerun.
Each iteration includes 20 serial detached Alpine starts, a single
`docker stats --no-stream` across all names and `docker rm -f` for all
20. Each run returned 160 distinct container IDs with positive memory
and PID counts across three warmups and five measurements. The original one-second sampling interval
accounts for about a second of Wick's 1.38–1.40 s median iteration. This
workload measures the whole lifecycle including sampling.

### Comparison after snapshot discovery

December 16, 2026, M3 Pro. Wick revision `67789d4` in ReleaseSafe
with Linux 6.12.121-wisp and Kiri 0.3.3 with Linux 6.18-kiri. Docker
29.10.2, Alpine index `deacde40308b`, Wick manifest `b5ac4df5e996`.
Kiri's old 0.3.2 daemon rejected the newly installed guest protocol.
Restarting it on 0.3.3 restored operation. Both engines reported two
vCPUs and 8 GiB configured. Kiri dynamically adjusted its memory target.
Wick ran first. All trials used explicit sockets and one engine at a time.
See [reproduction](#reproduce) for warmups, sample counts and commands.
Each cell gives median / slow tail. The five-sample tails are extremes.

| Workload | Unit | Kiri | Wick |
| --- | --- | ---: | ---: |
| CLI run | ms | 17.503 / 20.548 | 17.249 / 22.683 |
| CLI stdout | MiB/s | 294.055 / 291.849 | bounded lines |
| CLI stdin | MiB/s | 144.073 / 143.655 | closed |
| CLI build | ms | 463.614 / 517.213 | no BuildKit |
| Warm pull | ms | 217.636 / 227.354 | 230.731 / 256.552 |
| Parallel | containers/s | 163.703 / 149.449 | one attached slot |
| Bind write | MiB/s | 1841.761 / 1673.961 | 1861.059 / 1726.934 |
| Bind read | MiB/s | 18930.623 / 18029.862 | 5978.881 / 5668.707 |
| Volume write | MiB/s | 1783.282 / 1308.969 | 1054.328 / 825.349 |
| Volume read | MiB/s | 21790.286 / 21600.072 | 20686.259 / 19575.965 |
| CLI exec | ms | 16.971 / 23.140 | 15.782 / 17.226 |
| API lifecycle | ms | 2.289 / 4.426 | 1.136 / 1.328 |
| API exec | ms | 0.532 / 0.716 | 0.535 / 0.582 |
| Density | containers/s | 19.967 / 19.772 | two slots, no stats |
| iperf single | Gbit/s | 4.946 / 4.757 | registry restriction |
| iperf parallel | Gbit/s | 7.125 / 6.509 | registry restriction |
| HTTP connections | requests/s | 2691.995 / 2340.119 | nginx pull failed, InvalidSize |

Four of nine shared medians favored Wick. Docker run and bind writes
were within 2%, and the Docker run ranking reversed under Hyperfine.
The separate [attached lifecycle](#attached-lifecycle) check used
Hyperfine 2.0.0 without a shell, three warmups and 30 samples.
Docker run measured 17.152 / 20.807 ms on Kiri and 17.230 / 17.911 ms
on Wick. Native Wick took 3.184 / 4.173 ms. Wick's attached API
measured 1.171 / 1.408 ms with the Python timer.

| Detached API phase, ms | Kiri | Wick |
| --- | ---: | ---: |
| Create | 0.553 / 0.747 | 0.263 / 0.330 |
| Start response | 1.151 / 1.584 | 0.080 / 0.102 |
| Wait | 0.119 / 0.201 | 0.677 / 0.867 |
| Remove | 0.404 / 2.457 | 0.086 / 0.095 |

The engines acknowledge start at different points. Compare the full
lifecycle to include the work Wick defers to wait. Volume-write rates
have varied materially between runs. Repeat before attributing that
difference to an implementation change.

### Developer workloads after snapshot discovery

[Developer probe](../src/wick/harness/developer_bench.py) on the same machine and
VM sizing. Six pinned Alpine v3.24 ARM64 packages, 1,000 Lua source
files and a final output file. Each container runs as 65534:65534
without networking. Install uses a temporary user-mode apk database,
package signatures enabled, scripts disabled and no remote repositories.
Compile all sources into one Lua 5.4 bytecode file, execute it, and
verify the sum. Edit replaces the first file atomically inside the
timer and requires a different expected result on every invocation.
Warm rows use three warmups and five samples. Times are median / p95
in milliseconds. First use is one observation.

| Operation | Kiri live | Wick live | Wick snapshot | Wick tmpfs sync |
| --- | ---: | ---: | ---: | ---: |
| First install + build | 135.15 | 370.91 | 448.53 | 659.04 |
| Install in new container | 31.83 / 34.79 | 36.26 / 36.76 | 35.20 / 39.45 | 448.98 / 457.56 |
| Install + build in new container | 99.85 / 104.74 | 402.83 / 403.75 | 375.10 / 437.36 | 455.80 / 467.34 |
| Rebuild in running container | 76.60 / 77.34 | 415.65 / 421.04 | 360.10 / 366.48 | 22.95 / 23.85 |
| Save + rebuild in running container | 83.03 / 86.62 | 410.24 / 424.48 | immutable | 23.17 / 23.26 |

First use includes 93.78 ms APFS capture for the snapshot, added to
the measured Docker command. Sync includes staging within the command.
The image was already pulled and launched. Exclude VM boot, source
fixture creation, package download and final VM teardown. The running
container has its own installed compiler. It performs full recompiles.
The snapshot cannot observe live edits. The default live bind pays for
many small file operations even on repeat builds. Prioritize measuring
and reducing per-container replica population and small-file metadata
traffic. Retain the live bind as the visibility control.

For a separate first-use check, Alpine 3.21 was absent by tag on Kiri
and Wick used a fresh image store. Kiri's first pull took 1044 ms and
the first run took 23.75 ms. Wick took 2155 ms and 54.90 ms in the
completed live trial. The separate Wick matrix logged 37.19 ms
for host base preparation of Alpine latest. The Kiri store was retained and registry conditions vary.
These single observations do not establish a fully cold-cache ranking.
The first Kiri trial was stopped later during developer setup. Remote
repository lookup interfered with timing and system-wide installation
was denied on Wick. The table uses the successful offline user-mode
runs on both engines.

| CLI operation, ms | Kiri | Wick |
| --- | ---: | ---: |
| Run detached + immediate stop + remove | 48.30 / 51.40 | 45.22 / 46.78 |
| Stop alone, zero grace period | 15.52 / 16.45 | 14.93 / 15.17 |
| Exec true alone | 16.26 / 17.02 | 15.61 / 17.91 |
| Exec true with one sleeping sibling | 16.87 / 17.92 | 18.38 / 20.79 |

Wick requires the pair configuration for the two-service check and
serve for attached runs. Kiri reused the compiler service for the
sibling probe. The Wick pair used a fresh Alpine sleeper with the same
mount. This checks progress with an idle sibling. The four-way attached
workload remains unsupported.

| Engine / project mode | Idle CPU, % of one core | Idle RSS MiB | Sampled peak RSS MiB |
| --- | ---: | ---: | ---: |
| Kiri live | 2.17 | 391 | 434 |
| Wick live | 0.20 | 1849 | 1944 |
| Wick snapshot | 0.00 | 1912 | 2025 |
| Wick tmpfs sync | 0.20 | 1825 | 1954 |

One five-second CPU interval after image launch, then host RSS sampled
about every 100 ms during developer operations. Wick includes the
smoke VM process. Kiri sums its daemon and the Virtualization.framework
VM process. Dynamic ballooning, different guest memory accounting,
a short interval and 10 ms CPU counter resolution limit interpretation.
Zero denotes no observed tick. These samples exclude Docker client
processes, miss short peaks and do not measure total physical footprint.

### First and repeated sequential reads

Separate read-only 1 GiB probes after two empty launches. The snapshot
first read includes 0.347 ms capture for the three-entry fixture. All
other rows exclude image preparation. Repeated throughput is MiB/s.

| Policy | First read ms | Repeat median / slow tail |
| --- | ---: | ---: |
| Kiri primed | 282.59 | 19033.94 / 18281.61 |
| Wick snapshot | 299.45 | 20365.19 / 20196.69 |
| Wick experimental primed | 338.13 | 20835.03 / 20687.65 |

The snapshot verified isolation. Both primed runs passed same-mtime
edits, replacement and read-only checks. Earlier mapped-write failures
still rule out enabling the experimental policy for arbitrary live
writers. Keep these controls separate from the matrix's writable binds.

### Reproduce the developer probe

Use the setup in [Reproduce](#reproduce). Download the packages named
in `developer_bench.PACKAGES` from Alpine v3.24 main/aarch64 into
`$work`. The probe verifies all SHA-256 digests. Run only on an idle
test engine. It pulls Alpine and removes its 3.21 tag only if absent
before the test. Identify the daemon and its VM process with ps, then
set `kiri_pids` to their comma-separated PIDs. Start Kiri before
measuring it and stop it before Wick. Use fresh JSONL paths.

```sh
PYTHONPATH=wick python3 -B -c 'import developer_bench as b; print(*b.PACKAGES, sep="\n")' |
while read -r pkg; do
  curl -fsSL "https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/$pkg" -o "$work/$pkg" || exit 1
done
python3 -B src/wick/harness/developer_bench.py "$HOME/.kiri/run/docker.sock" "$kiri_pids" "$work" "$work/dev-kiri.jsonl"
python3 -B src/wick/harness/parity_bench.py kiri-primed "$HOME/.kiri/run/docker.sock" "$work/kiri-read.jsonl"
kiri engine stop
for mode in pair live sync snapshot; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --developer "$mode" \
    "$work" "$work/dev-$mode.jsonl" "$work/seed.ext4" || exit 1
done
for mode in primed snapshot; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image "--bind-$mode" \
    "$work/read-$mode.jsonl" "$work/seed.ext4" || exit 1
done
```

### Guarded live reads

M3 Pro, two vCPUs, 8 GiB, same sampling rules as above. Docker 29.10.2,
Kiri 0.3.2 and Wick ReleaseSafe. Alpine index `deacde40308b`, Wick
manifest `b5ac4df5e996`. The Kiri run used a temporary iperf3 launcher
to resolve its local library dependency. Each column gives median / slow tail.

| Workload | Unit | Kiri | Wick |
| --- | --- | ---: | ---: |
| CLI run | ms | 15.865 / 16.256 | 15.128 / 15.514 |
| CLI stdout | MiB/s | 289.544 / 288.759 | bounded lines |
| CLI stdin | MiB/s | 150.362 / 148.648 | closed |
| CLI build | ms | 414.626 / 487.311 | no BuildKit |
| Warm pull | ms | 232.777 / 234.711 | 231.450 / 280.197 |
| Parallel | containers/s | 174.171 / 172.863 | one attached slot |
| Bind write | MiB/s | 1999.817 / 1968.842 | 2179.276 / 1912.096 |
| Bind read | MiB/s | 19565.181 / 19224.722 | 6110.528 / 5942.650 |
| Volume write | MiB/s | 662.988 / 486.805 | 1715.713 / 1519.839 |
| Volume read | MiB/s | 23391.524 / 23108.995 | 21950.364 / 21748.538 |
| CLI exec | ms | 14.271 / 16.166 | 14.781 / 19.344 |
| API lifecycle | ms | 1.962 / 2.325 | 1.094 / 1.231 |
| API exec | ms | 0.473 / 0.596 | 0.498 / 0.560 |
| Density | containers/s | 21.922 / 21.228 | two detached slots |
| iperf single | Gbit/s | 31.536 / 30.070 | registry restriction |
| iperf parallel | Gbit/s | 38.775 / 38.572 | registry restriction |
| HTTP connections | requests/s | 2965.390 / 2875.827 | nginx pull failed, InvalidSize |

Five of nine shared medians favored Wick. Warm pull differed by less
than 1% and had a worse tail. Volume writes varied from 1209 to 1716
MiB/s between runs. Warm live bind reads remain the largest gap.
Wick transferred eight GiB from the host across warmups and samples.
The engines have different guest caching behavior.

### Full rerun after warm create optimization

All 17 rows ran on Kiri. Wick completed nine, skipped seven known
gaps and failed the nginx pull with InvalidSize. The CLI rows use
the same stock Docker binary and Python timer on both engines.

| Workload | Unit | Kiri | Wick |
| --- | --- | ---: | ---: |
| cli.run | ms | 17.22 / 20.62 | 17.72 / 19.95 |
| cli.exec | ms | 15.20 / 16.82 | 15.99 / 17.97 |
| api.lifecycle | ms | 1.948 / 2.387 | 1.197 / 1.475 |
| api.exec | ms | 0.441 / 0.531 | 0.958 / 1.087 |
| cli.pull.warm | ms | 212 / 222 | 216 / 248 |
| storage.bind.write | MiB/s | 2067 / 1811 | 1594 / 483 |
| storage.bind.read | MiB/s | 20068 / 19626 | 2085 / 2002 |
| storage.volume.write | MiB/s | 1847 / 647 | 1739 / 1037 |
| storage.volume.read | MiB/s | 21789 / 14021 | 20011 / 19951 |
| cli.stdout | MiB/s | 290 / 184 | Bounded output |
| cli.stdin | MiB/s | 205 / 179 | Closed stdin |
| cli.build | ms | 375 / 400 | No BuildKit |
| cli.parallel | containers/s | 149 / 138 | One attached slot |
| resources.density | containers/s | 20.71 / 20.26 | Two slots, no stats |
| network.iperf.single | Gbit/s | 5.07 / 4.86 | Image outside library scope |
| network.iperf.parallel | Gbit/s | 7.40 / 7.28 | Image outside library scope |
| network.http.connections | requests/s | 2973 / 2952 | Image pull failed |

Pair lifecycle create took 269 µs on Wick and 485 µs on Kiri. Exec
create/start took 107/846 µs on Wick and 82/358 µs on Kiri. Investigate
exec start and warm direct-I/O bind reads first. Kiri volume writes
varied from 609 MiB/s in the earlier run to 1847 here. Avoid inferring
a stable volume-write ranking from five samples.

### Warm create optimization

The [attached probe](#attached-lifecycle) ran in original, optimized,
optimized, original order against fresh VMs. Original was e8893ed.
Pool two sets of 30 measured samples per version. API phases use
Python and CLI rows use Hyperfine 2.0.0 without a shell.

| Operation | Original median ms | Optimized median ms |
| --- | ---: | ---: |
| Create phase | 1.176 | 0.281 |
| Attached API | 2.415 | 1.357 |
| Native wick run | 4.050 | 3.470 |
| Docker run on Wick | 17.402 | 17.687 |

Both repetitions improved create, attached API and native run. Docker
CLI results changed direction between repetitions. A separate 30-run
Hyperfine check of Docker on Kiri measured 16.843 ms median and 18.614 ms
p95. Keep the native client out of the stock Docker comparison.

[Image staging](../src/wick/images/image.zig) now starts with 64 KiB of local
scratch. A manifest over 16 KiB or exhausted JSON parsing space retries
once with the existing 8 MiB arena before writing launch data. Both
paths read the same open manifest and verify manifest and config digests.
No cross-run cache or change in tag freshness is required.

### Earlier resource comparison

The earlier HTTP row was rerun separately after fixing the client import.

| Workload | Unit | Kiri | Wick 2 CPU / 8 GiB | Earlier Wick 1 CPU / 256 MiB |
| --- | --- | ---: | ---: | ---: |
| cli.run | ms | 17.46 / 23.36 | 19.54 / 21.90 | 19.73 / 22.33 |
| cli.exec | ms | 16.23 / 22.08 | 15.94 / 18.51 | 16.90 / 19.73 |
| api.lifecycle | ms | 2.126 / 2.389 | 1.944 / 2.196 | 1.797 / 2.072 |
| api.exec | ms | 0.462 / 0.529 | 0.938 / 1.072 | 0.624 / 0.711 |
| cli.pull.warm | ms | 208 / 238 | 217 / 263 | 854 / 870 |
| storage.bind.write | MiB/s | 2116 / 2032 | 1828 / 1754 | 2654 / 2516 |
| storage.bind.read | MiB/s | 19677 / 18926 | 2024 / 2005 | 4069 / 4000 |
| storage.volume.write | MiB/s | 609 / 256 | 1741 / 1579 | 1747 / 1473 |
| storage.volume.read | MiB/s | 21061 / 20711 | 19897 / 19635 | 4115 / 3331 |

Only the two-CPU serve run includes the new pull code. The pair and NAT
runs used the preceding connection-reuse revision. Only serve times pulls.
The matched configuration closes most of the volume read gap. Direct
VirtioFS bind reads still cross the VM boundary, and the earlier bind
write lead disappeared. API exec also slowed. Vary CPU count with RAM
fixed before attributing these changes to SMP scheduling.

### Warm pull

| Two CPUs, 8 GiB | Median / p95 ms |
| --- | ---: |
| Wick fresh client and token per pull | 849 / 879 |
| Wick pooled connections and scoped token | 280 / 310 |
| Wick with conditional index GET | 217 / 263 |
| Kiri isolated repeat | 199 / 204 |

Token acquisition took about 220 ms on the original warm path. One
serial endpoint now owns a client with at most three idle connections,
one anonymous repository token and one index up to 32 KiB. Tokens expire
15 seconds early with a four-minute cap. A stale connection or rejected
token can retry once within the original 15-second deadline.

Every pull contacts the registry. A matching repository/tag sends the
quoted SHA-256 of the previous index as `If-None-Match`. HTTP 304 reuses
the bytes and HTTP 200 replaces them. Oversize indexes use full GETs.
All eight repeat requests returned 304. An initial trial timed out while
draining a bodyless 304 and was excluded after fixing that handling.
Wick still verifies the local manifest, config and layers. Deliberately
damaging a cached layer failed the pull, preserved the reference and
allowed recovery after restoring the layer. Network timing varies, so
repeat both engines together before claiming parity.

| Remaining workload | Kiri median / tail | Wick disposition |
| --- | ---: | --- |
| cli.stdout | 190 / 188 MiB/s | Attached output limited to bounded text |
| cli.stdin | 204 / 203 MiB/s | Closed stdin |
| cli.build | 456 / 480 ms | No BuildKit |
| cli.parallel | 167 / 164 containers/s | Four simultaneous runs exceed one attached slot |
| resources.density | 20.94 / 20.19 containers/s | Two detached slots, no stats |
| network.iperf.single | 25.60 / 24.91 Gbit/s | networkstatic/iperf3 outside library scope |
| network.iperf.parallel | 34.33 / 34.23 Gbit/s | Same restriction |
| network.http.connections | 2718 / 2669 requests/s | nginx:alpine pull failed with InvalidSize before networking |

### Earlier small-guest findings

- Bind writes rose from 221 to 2654 MiB/s. The 4 KiB write limit caused 262,144 requests per GiB. A 128 KiB
  limit adds 124 KiB per fixed worker input buffer. Total serve filesystem
  submissions fell from 2,163,806 to 132,190. No writeback caching was added.
- A validated printable argument list up to 15 bytes including separators
  now rides in the J or M command. Empty arguments, whitespace, overrides
  and larger lists retain staging. No shell parsing. Across 66 execs the
  pair made 989 filesystem submissions, down from 1,517. Median API
  create/start fell from 159/666 to 102/520 µs. Kiri measured 88/372 µs.
  Guest launch still reads settings and enters namespaces. Profile those
  costs before changing isolation. CLI process and protocol overhead
  obscure much of the API difference.
### Reproduce

Use a disposable, idle Kiri engine. Install Docker CLI, buildx and iperf3.
Prepare the stock, generation and streaming images
with `zig build kernel kernel-generation kernel-stream`. Use the generation
image for serial live binds. Substitute the stock image for the historical
direct comparison and label the result separately. The stock pool skips the two bulk I/O rows.
BuildKit state and pulled images can remain cached. Use fresh output paths.

```sh
work=$(mktemp -d /private/tmp/wick-parity.XXXXXXXX)
mkdir "$work/stage"
zig run src/wick/runtime/disk.zig -- "$work/seed.ext4" 2048
kiri engine start
python3 -B src/wick/harness/parity_bench.py kiri "$HOME/.kiri/run/docker.sock" "$work/kiri.jsonl"
kiri engine stop
parity_wick() {
  zig build wick-cli -Dwick=true -Dwick-parity=true -Dtree=true -Dfs-root="$work/stage" -Doptimize=ReleaseSafe "$@"
}
parity_wick -- zig-out/kernel-stream/Image --parity pair "$work/pair.jsonl"
parity_wick -Dwick-volumes=true -- zig-out/kernel-generation/Image --parity serve "$work/serve.jsonl" "$work/seed.ext4"
parity_wick -Dwick-nat=true -- zig-out/kernel/Image --parity nat "$work/nat.jsonl"
python3 -B src/wick/harness/parity_bench.py compare "$work/kiri.jsonl" "$work/serve.jsonl" "$work/pair.jsonl" "$work/nat.jsonl"
```

For the Markdown table, replace `compare` with `compare-md` and keep the
same four file arguments. This also counts strictly faster medians and
slow tails before rounding. Both modes require complete sample sequences
or explicit dispositions.
A speed ratio above one favors Wick. Keep raw JSONL local. Both clients
use isolated Docker configuration and explicit sockets. Use the default
buildx builder on that socket. The three-layer build disables cache.
Run and storage use isolated networking without a sleeping sibling on
both engines. API lifecycle and exec share a guest with a sleep holder.
Use API 1.47 on Kiri and 1.52 on Wick, time through exec EOF and verify
exit status outside the timer. Storage wraps dd in sh -ec to silence
progress and check file length before reads. Transfers use 200 MiB.
Density starts 20 sleepers sequentially, gathers stats and removes them.
Parallel starts four simultaneously. HTTP opens 200 new connections,
iperf3 runs one or four streams for five seconds over loopback.
Network containers are explicitly removed.

## Direct bind reads

On December 15, 2026 the isolated probe used the same M3 Pro and Docker
CLI as the matrix, with ARM64 Alpine manifest
`sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a`
on both engines. The host wrote and synced a fresh 1 GiB file before timing.
Each pass includes Docker launch, size check, `dd bs=1M` to /dev/null and
removal. The first pass can hit the host cache. Three warmups precede
five timed runs. Each guest had 8 GiB configured RAM.

| Wick with handoff tracing | First MiB/s | Warm median MiB/s | Slowest warm MiB/s |
| --- | ---: | ---: | ---: |
| 1 vCPU, 128 KiB | 2,907 | 4,323 | 4,281 |
| 1 vCPU, 512 KiB | 4,292 | 7,063 | 6,609 |
| 2 vCPUs, 128 KiB | 1,760 | 2,157 | 2,114 |
| 2 vCPUs, 512 KiB | 3,148 | 4,720 | 4,704 |

Negotiating [FUSE_MAX_PAGES](https://github.com/torvalds/linux/blob/v6.12/fs/fuse/inode.c#L1226-L1231)
allows [direct reads](https://github.com/torvalds/linux/blob/v6.12/fs/fuse/file.c#L1440-L1516)
of 128 guest pages. Data requests fell from 8,192 to 2,048 per GiB.
The worker reserves another 384 KiB for replies. Writes and READDIRPLUS
retain their 128 KiB limits. Across the two-vCPU probe, cumulative READ
queue time fell from 350 to 70 ms, service from 631 to 561 ms and delivery
from 1,002 to 517 ms. Measure time spent parking peers separately before
attributing the remaining CPU-count difference to synchronization.

| Tracing off, 2 vCPUs | First MiB/s | Warm median MiB/s | Slowest warm MiB/s |
| --- | ---: | ---: | ---: |
| Wick ReleaseSafe, 512 KiB | 3,241 | 4,799 | 4,669 |
| Kiri 0.3.2 | 5,464 | 21,130 | 18,037 |

Both engines saw a two-byte host edit across the 512 KiB boundary on
reopen with size and mtime preserved. The wider warm gap suggests testing
cache reuse and invalidation. This probe cannot establish Kiri's cache
policy or visibility through an already open handle. Wick retains direct
I/O and zero leases. The separate matrix serve rerun with guest-written
data measured 4,540 MiB/s warm on Wick.

Use the setup and `parity_wick` function above. Run each engine alone.
Repeat Wick with fresh paths and `-Dtree-handoff=true` for tracing and
`-Dwick-single-cpu=true` for one vCPU.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --bind-read "$work/reads.jsonl" "$work/seed.ext4"
kiri engine start
python3 -B src/wick/harness/parity_bench.py kiri-read "$HOME/.kiri/run/docker.sock" "$work/kiri-read.jsonl"
kiri engine stop
```

### Live read transfer matrix

M3 Pro, ReleaseSafe, pinned Linux 6.12.121-wisp, two vCPUs and 8 GiB.
Use the Docker parity setup above with a fresh output path for each run.
Omit either or both build flags to isolate request size and ring depth.
Choose `pages` for direct placement, `merge` to combine adjacent pages or
`staged` for a separate host reply buffer.

```sh
parity_wick -Dwick-volumes=true -Dfs-wide=true -Dfs-deep=true -- zig-out/kernel/Image --bind-flow pages "$work/flow.jsonl" "$work/seed.ext4"
python3 -B src/wick/harness/parity_bench.py host-flow "$work/host.jsonl"
```

Each invocation reads one host-warm GiB through a writable live mount
with the stock Docker CLI and Alpine `dd bs=1M`. Rates include launch,
wait and removal. First is one cold guest pass. Warm columns show median
MiB/s over five runs after three warmups. Two and four readers divide
the same GiB into disjoint ranges in one container and report aggregate
throughput. CPU seconds cover the first 13 GiB of single-reader work,
including four additional passes in one container.

| Path | Ring | First | One | Two | Four | CPU s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 512 KiB staged | 256 | 3,251–4,072 | 4,463–4,516 | 4,925–5,198 | 4,790–5,210 | 3.11–3.26 |
| 512 KiB pages | 256 | 4,030–4,551 | 5,131–5,214 | 5,626–5,657 | 5,131–5,667 | 2.75–2.78 |
| 512 KiB merged | 256 | 2,173–4,091 | 3,720–6,112 | 4,267–6,307 | 4,503–5,693 | 2.54–3.50 |
| 512 KiB pages | 512 | 4,722 | 6,014 | 8,326 | 8,010 | 2.56 |
| 512 KiB merged | 512 | 4,259 | 6,035 | 8,330 | 8,222 | 2.58 |
| 1 MiB pages | 512 | 4,700 | 7,579 | 7,506 | 7,479 | 1.86 |
| 1 MiB merged | 512 | 4,579 | 7,686 | 8,065 | 7,533 | 1.87 |
| 1 MiB pages | 1,024 | 4,929–5,698 | 7,540–7,884 | 9,152–9,663 | 8,955–9,658 | 1.78–1.84 |
| 1 MiB merged | 1,024 | 5,023–5,925 | 7,728–7,784 | 9,644–9,806 | 9,259–9,715 | 1.79–1.83 |

Ranges span two separate VMs at 256 entries and three at 1,024.
Each 512 entry row is one VM. The 512 KiB merged runs varied widely.
Use the repeated 1 MiB results to judge merging. In a separate 1 MiB,
1,024-entry test with a 750 ms injected read delay, sibling inline exec
finished in 28.89 ms during the stall and the copied file matched.

**Request size.** The 1 MiB configuration halves the full-size reads per
GiB from 2,048 to 1,024. Linux 6.12.121 `fs/fuse/fuse_i.h` limits the
negotiated request to 256 pages. The cost includes another 512 KiB of
reply capacity per worker and larger split queue scratch arrays.

**Pipelining.** Each full request needs 128 or 256 data descriptors plus
headers. A 256 or 512 entry ring respectively holds only one such read.
With 1,024 entries, about 16,300 out of 29,729 placements had another
read ready before guest reentry, compared with zero at 512. The worker
still processes one request at a time. Linux 6.12.121
`fs/fuse/file.c:fuse_direct_read_iter` uses a synchronous path for
blocking reads. Enabling async direct I/O alone cannot pipeline this
single-reader workload.

**Shared memory.** Direct placement already sends `preadv` into pinned
guest RAM. Merging adjacent destinations in descriptor order reduced
256 vectors to 142–148 on average across three deep runs. The single-reader
medians overlapped the unmerged range. The host-only Python control
reuses an anonymous shared mapping for each chunk, with neither VM nor
guest copy. At 512 KiB it reached 16,331 MiB/s with page vectors and
18,133 with one span. At 1 MiB it reached 16,779 and 19,069 respectively.
This measures one warm copy under favorable reuse conditions. A target
of 15,000 MiB/s allows 68.3 ms/GiB including launch. The 1 MiB vector
control alone took 61.0 ms/GiB. A bounce buffer would add a copy.
Mapping mutable host files directly would require a safe protocol for
truncation, revocation and guest access beyond authorized bytes.

The harness checks same-mtime edits on held and reopened descriptors,
atomic replacement, and two byte-for-byte copies of 8 MiB plus 317
random bytes around a mapped edit crossing the 1 MiB boundary. These
are ordered edits. Concurrent writers can still race the read. Direct
runs require 31,155,290,746 placed bytes including the partial EOFs.
The staged control requires zero. No guest file cache is enabled.

### Mapped host copies

Run `zig run src/wick/harness/mapped_bench.zig -lc -O ReleaseSafe` on macOS.
The [host probe](../src/wick/harness/mapped_bench.zig) creates and unlinks a private
file, then tests visibility and truncation before populating a fixed
1 GiB fixture. No guest RAM or live project files are involved.

On the M3 Pro, Mach reads saw both a shared mapped edit and a pwrite.
After truncation to 317 bytes, `mach_vm_read_overwrite` still reported
a full 4 KiB copy at offset zero, with a zero byte at offset 317.
`pread` returned 317. A Mach copy at offset 65,536 failed. A successful
VM copy cannot supply the FUSE read length. Checking size before and
after a copy can miss truncation and regrowth between the checks.

Two independent runs, median milliseconds of five passes after two
warmups, alternating method order. Each 1 MiB chunk goes to 256 reused
4 KiB destinations permuted by stride 37. Verify the final chunk after
each pass. Raw mapped loads only run on the fixed, private fixture.

| Host path | 64 MiB | 1 GiB |
| --- | ---: | ---: |
| preadv | 3.98 / 3.92 | 66.28 / 65.21 |
| Raw mapped copy | 2.40 / 2.45 | 39.15 / 37.12 |
| Mach per destination | 12.26 / 11.92 | — |
| Mach to scratch offset by 64 bytes, then scatter | 10.37 / 10.40 | — |
| Mach to aligned scratch, then scatter | 6.53 / 6.44 | — |
| Aligned with two size checks per chunk | 6.57 / 6.37 | — |

Keep preadv for live binds. Only revisit raw mapping for sources whose
size and backing lifetime are controlled through the last read.

### Parallel host reads

M3 Pro, stock Linux 6.12.121-wisp, 2 vCPUs, 8 GiB, ReleaseSafe,
1 MiB requests and a 1,024 entry ring. Use the [transfer matrix](#live-read-transfer-matrix)
setup. Run one VM at a time with a fresh output per run.

```sh
for method in pages parallel; do
  parity_wick -Dwick-volumes=true -Dfs-wide=true -Dfs-deep=true \
    -- zig-out/kernel/Image --bind-flow "$method" "$work/host-$method.jsonl" "$work/seed.ext4" || exit 1
done
```

A temporary native host control used a warm 1 GiB file and a reused
1 MiB destination with 256 page vectors permuted by stride 37. Median
of five passes was 56.2 ms for preadv and 42.0 ms for two half-size
preadv calls writing directly. The latter can overwrite bytes after a
short first read, so it was only measured on a fixed scratch file.
Staging the suffix took 61.7 ms at 50/50. The 640/384 KiB split took
53.6 ms in a separate sweep. See [ownership and short reads](NOTES.md#parallel-host-reads).

Tracing off, MiB/s. First is one pass per VM. Warm rates are medians
of five Docker invocations after three warmups. Multiple readers divide
one GiB. CPU seconds cover 13 GiB of single-reader work. Excluded one
serial trial that overlapped the Zig build checks.

| Path | First | One reader | Two readers | Four readers | CPU s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Serial | 4,800 | 7,985 | 9,933 | 9,835 | 1.79 |
| Parallel | 6,224 | 7,971 | 10,253 | 9,950 | 2.09 |
| Serial | 5,907 | 8,116 | 9,993 | 9,726 | 1.76 |
| Parallel | 6,366 | 8,484 | 10,551 | 9,951 | 2.05 |
| Parallel | 6,407 | 8,451 | 10,721 | 10,126 | 2.06 |
| Serial | 5,717 | 8,145 | 9,851 | 9,397 | 1.77 |

Median of VM medians improved 4.1% for one reader and 6.2% for two.
Median CPU time rose 16.4%. Each parallel run joined 29,729 pairs,
with 11,683,233,792 bytes copied from scratch out of 31,155,290,746
delivered to guest pages. Ordered edits, atomic replacement, held
descriptors, mapped edits and byte comparisons with short EOF passed.

Separate runs with `-Dtree-handoff=true` measured seven warm 1,024-call
passes per mode. Median worker service fell from 59.84 to 54.64 ms/GiB.
The request span fell from 108.60 to 102.99 ms/GiB. Keep this opt-in
given CPU cost and the possibility of mixed versions during racing writes.

### Live guest reads and interrupt delivery

Same hardware, VM and 1 MiB / 1,024 descriptor configuration as the
[live transfer matrix](#live-read-transfer-matrix). Use the offline
`wick-test` image to time the guest loop separately from Docker startup.
Run each method with and without `-Dfs-local-status=true`, using a new
output path each time. Add `-Dtree-handoff=true` for separate diagnostics.

```sh
for method in live-read live-sendfile; do
  parity_wick -Dwick-volumes=true -Dfs-wide=true -Dfs-deep=true \
    -- zig-out/kernel/Image --bind-copy "$method" "$work/$method.jsonl" "$work/seed.ext4" || exit 1
done
```

Each run reads one GiB three times on one descriptor and verifies a
fourth pass byte for byte. Only the first pass changes syscall. All four
GiB must reach the host. Ordinary reads placed four GiB directly in
4,096 requests. With `sendfile` to /dev/null the three ordinary passes
placed three GiB. The first pass used 16,384 staged requests averaging
64 KiB. The timed sink discards bytes, so only its length is checked.

Linux 6.12.121 `fs/fuse/file.c:fuse_direct_io` extracts the application's
pages through `fuse_get_user_pages` and releases them after synchronous
completion. The aligned live read already uses the caller's destination.
`fuse_splice_read` selects `copy_splice_read` on FOPEN_DIRECT_IO.
The [cached copy experiment](#guest-copy-control) measured a different
path. Its saving cannot be subtracted from live bind timings.

Guest first-pass milliseconds, tracing off, two independent VMs per
cell. Run order was owner read, owner sendfile, local sendfile, local
read, then the reverse. Guest timing excludes container startup.

| Interrupt status | read | sendfile |
| --- | ---: | ---: |
| Owner | 113.99 / 115.25 | 672.11 / 781.04 |
| Local | 138.17 / 113.45 | 758.31 / 645.19 |

For the separate traced Docker `dd` runs, these are individual column
medians over the seven full warm passes retained by the eight-run trace,
in ms/GiB. Delivery includes publication, which took about 0.045 ms.
The gap includes guest execution and peer parking. A local register
read still exits HVF but avoids returning to the VM owner for that read.

| Interrupt status | Span | Queue | Host service | Delivery | Gap | Owner returns in gaps |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Owner | 118.14 | 8.09 | 65.66 | 10.12 | 34.87 | 3,069 |
| Local | 114.68 | 6.63 | 65.16 | 8.61 | 34.35 | 2,046 |

Tracing off, owner/local/local/owner, fresh VMs. Each warm rate is
the median of five timed Docker runs in MiB/s. CPU seconds cover
the first 13 GiB. Use `--bind-flow pages` with the flags above.

| Interrupt status | First | One reader | Two readers | Four readers | CPU s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Owner | 5,411 | 7,236 | 9,258 | 8,885 | 1.84 |
| Local | 5,036 | 7,328 | 9,197 | 8,698 | 1.91 |
| Local | 5,358 | 7,384 | 9,286 | 8,940 | 1.89 |
| Owner | 5,278 | 7,324 | 9,421 | 8,697 | 1.90 |

Averaging the two single-reader medians per mode gives a 1.0% gain.
Two-reader throughput fell slightly. Keep this opt-in. All four VMs
passed the live edit and byte checks above. With local reads enabled,
a sibling exec completed in 36.06 ms during the 750 ms delayed read
and the copied file matched. Host service still dominates the budget.

### Smaller direct reads and guest concurrency

Same M3 Pro and 1 MiB, 1,024 descriptor setup as above. The offline
`wick-test` process reads exactly 32 MiB into prefaulted memory. It
uses one descriptor and either one thread or two threads alternating
disjoint chunks with positional reads. The guest timer includes thread
creation and join. Container startup, buffer initialization and SHA-256
verification are outside the timer. Every pass verifies the entire
result against the host digest. This uses fresh destinations across a
32 MiB buffer, unlike the 1 MiB buffer reused by the earlier read loop.

Run order was normal, pages, pages, normal in separate VMs. Each cell
shows both warm medians in MiB/s, five samples after one warmup. Two
threads report aggregate throughput for the same 32 MiB. Normal uses
direct placement only at 1 MiB. Pages allows any exact whole-page
request. The 1 MiB row controls for variation with identical placement.

| KiB | Normal, one | Pages, one | Normal, two | Pages, two |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 120 / 116 | 109 / 107 | 213 / 207 | 210 / 216 |
| 16 | 453 / 446 | 406 / 400 | 812 / 795 | 885 / 868 |
| 64 | 1,403 / 1,317 | 1,474 / 1,429 | 2,464 / 2,296 | 2,470 / 2,427 |
| 128 | 2,843 / 2,320 | 2,213 / 2,259 | 3,005 / 3,570 | 3,767 / 3,723 |
| 256 | 3,628 / 3,629 | 3,160 / 3,269 | 5,759 / 5,375 | 4,625 / 4,577 |
| 512 | 4,859 / 4,568 | 4,260 / 4,148 | 6,172 / 5,667 | 5,283 / 5,159 |
| 1,024 | 5,161 / 5,009 | 5,091 / 4,984 | 5,329 / 5,694 | 5,764 / 5,748 |

Each VM read 2,688 MiB. Normal placed 384 MiB directly. Pages placed
all 134,784 requests directly with 30,453 and 30,521 queued successors.
Two callers can overlap work on the stock guest. This requires independent
requests from the application. A single blocking call still waits.
Keep smaller placements opt-in given the regressions at several sizes.

Four first-pass 1 GiB sendfile trials per method took 687–797 ms with
the existing path and 657–717 ms with all pages eligible. Both needed
16,384 requests. All four GiB including readbacks went through direct
placement with the latter. Two live flow runs also passed held-handle,
reopen and replacement checks. The untimed copies used 64 KiB reads,
a mapped edit across that boundary with restored mtime, and a 317-byte
tail. Two five-byte probe reads also qualified, giving exactly
31,155,290,756 placed bytes per run.

Use the parity helper and a fresh output path per trial. The size sweep
also accepts `staged` to disable placement at every size.

```sh
for method in normal pages; do
  parity_wick -Dwick-volumes=true -Dfs-wide=true -Dfs-deep=true \
    -- zig-out/kernel/Image --bind-sizes "$method" "$work/sizes-$method.jsonl" "$work/seed.ext4" || exit 1
done
parity_wick -Dwick-volumes=true -Dfs-wide=true -Dfs-deep=true \
  -- zig-out/kernel/Image --bind-copy live-pages-sendfile "$work/splice.jsonl" "$work/seed.ext4"
parity_wick -Dwick-volumes=true -Dfs-wide=true -Dfs-deep=true \
  -- zig-out/kernel/Image --bind-flow small "$work/small.jsonl" "$work/seed.ext4"
```

### Paired direct reads

[Build the isolated guest](KERNEL.md#paired-direct-read-experiment).
The [paired path](NOTES.md#paired-direct-reads) overlaps preparation
and release of two sets of pages within one blocking read. Host I/O
remains ordered. Each trial runs the same offline ARM64 program on
two vCPUs and 8 GiB, ReleaseSafe host, tracing off. Use the parity
helper above. Repeat with `-Dfs-wide=true -Dfs-deep=true` for the
1 MiB ceiling. Use distinct output paths for each run.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image \
  --bind-pipeline stock "$work/stock.jsonl" "$work/seed.ext4"
parity_wick -Dwick-volumes=true -- zig-out/kernel-pipeline/Image \
  --bind-pipeline paired "$work/paired.jsonl" "$work/seed.ext4"
```

Each cell gives the median ms/GiB of three passes in one process for
each fresh VM. The timer covers blocking read calls only. A fourth
pass verifies every byte against a deterministic 4 MiB pattern.
The host checks the kernel's first successful pair marker against
the negotiated chunk and requires 12,894,340,338 project bytes.
Boundary cases verify both sides of EOF, file position, untouched
suffixes, a protected second half and a fully inaccessible destination.
The experiment did not inject a host I/O error in the second half.

| FUSE ceiling / kernel | 1 MiB syscall | 2 MiB syscall | 4 MiB syscall |
| --- | ---: | ---: | ---: |
| 512 KiB stock | 147.38 / 150.42 | 147.76 / 151.67 | 150.95 / 161.01 |
| 512 KiB paired | 144.71 / 157.03 | 143.77 / 151.88 | 149.66 / 167.13 |
| 1 MiB stock | 113.08 / 111.52 / 117.18 | 115.46 / 112.04 / 112.18 | 134.41 / 121.96 / 108.51 |
| 1 MiB paired | 113.30 / 113.66 / 112.87 | 113.16 / 112.50 / 108.18 | 118.15 / 115.72 / 110.54 |

The 512 KiB order was paired/stock/stock/paired. The 1 MiB order
was stock/paired/paired/stock/paired/stock. At the wider ceiling
a 1 MiB syscall never enters the paired path. Larger requests showed
no consistent improvement across run orders.

With 512 KiB requests, separate `--bind-flow pages` runs included
Docker startup and the usual 1 MiB Alpine dd loop. Stock warm medians
were 6,094 and 6,074 MiB/s. Paired reached 5,861 and 5,961 MiB/s.
Both kernels passed ordered edits with restored mtime, replacement,
held and reopened handles, mapped edits and byte verification. On the
paired kernel sibling exec finished in 56.06 ms during the injected
750 ms stall (`--bind-delay`). Keep the stock image as the default.

### Peer parking and guest cache trials

Same host, image and 8 GiB profiles as above. With `-Dtree-handoff=true`,
`publish_ns` measures the part of delivery spent copying replies and completing
the queue. `park_ns` measures the owner's kick and wait barrier while an FS
request is outstanding. This can overlap service and delivery and excludes
barriers outside the request. These counters must not be added together.

| Direct I/O | Warm MiB/s | READ calls | Service ms | Delivery ms | Publish ms | Park ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 vCPU | 5,980 | 18,505 | 616 | 423 | 348 | 0 |
| 2 vCPUs | 4,183 | 18,505 | 654 | 578 | 367 | 129 |

Totals cover nine 1 GiB passes and the small visibility checks before adding
the four-pass batch. The two-vCPU run crossed 18,505 barriers while READs
were in flight. Even eliminating that entire measured interval would leave
much of the throughput difference unexplained.

The extended `--bind-read` probe then added four passes in one container.
In A/B/B/A order, A used the original event wait from `8175d64` with the
same instrumentation and B checked for acknowledgement up to 512 times
before entering that wait. All four runs used two vCPUs. CPU seconds are
the change in macOS `ps -o time=` for the Wick VM process across the 13 GiB,
excluding the Docker CLI, image pull, file creation and visibility checks.

| Wait | Warm MiB/s | Four-pass MiB/s | READ park ms | CPU seconds |
| --- | ---: | ---: | ---: | ---: |
| Event | 4,623 | 4,935 | 165 | 3.11 |
| Bounded spin | 4,975 | 5,532 | 134 | 3.05 |
| Bounded spin | 5,000 | 5,441 | 140 | 3.10 |
| Event | 4,583 | 4,932 | 169 | 3.17 |

Keep the bounded spin. The average of the two warm medians improved by
8.4%. Every peer must still acknowledge before the owner accesses guest
buffers. The change applies to all SMP exits. This trial does not measure
CPU costs under host contention or performance outside bind reads.

| Tracing off, 2 vCPUs | First MiB/s | Warm median MiB/s | Slowest warm MiB/s | Four-pass MiB/s |
| --- | ---: | ---: | ---: | ---: |
| Wick with bounded spin | 3,336 | 4,954 | 4,863 | 5,405 |
| Kiri 0.3.2 | 4,941 | 19,896 | 19,749 | 26,364 |

Both saw the boundary edit, the next byte on a held descriptor, the
reopened contents in that same container and a replacement on the next
launch. A ready/go file handshake orders the held read after the host
edit. The host restores the original mtime before signalling.

Temporary project-only cache trials used two vCPUs. The first buffered
1 GiB run exceeded Wick's five-second command deadline with zero readahead.
Subsequent trials returned the smaller of the requested readahead and 512 KiB
at INIT. A one-file prototype compared node ID, size and host ctime at OPEN,
setting FOPEN_KEEP_CACHE only on a match. It reached 1,775 MiB/s with zero
entry lifetime and 1,811 MiB/s with a 500 ms child entry lifetime. Each
transferred all nine GiB. Both missed a same-size, restored-mtime edit
through an open descriptor. Reopening and atomic replacement passed.

An unconditional KEEP_CACHE control with the 500 ms lifetime also missed
the reopen in the same container. It measured 1,771 MiB/s across containers
and 5,878 MiB/s for four passes inside one container including the first
fill. OPEN logs showed a new FUSE node ID on every launch and the same ID
on all four opens inside the batch. At that revision each child mounted
VirtioFS in its private namespace. Retaining cached pages across launches
required preserving identity beyond that scope.
Keep the experiments out of live binds. Any persistent cache must isolate
project grants, handle revocation and invalidate held pages and replaced
names before serving another read. Metadata validation on open is insufficient.

### Persistent mount results

The [PID 1 mount](PROJECTS.md#persistent-source-mount) now survives image
launches. Same host and Alpine image as the direct probe, two vCPUs, 8 GiB
configured RAM, one engine at a time, tracing off. The first two rows
use identical read-only Docker binds. The third uses the ordinary writable
live bind as a reference. All rates are MiB/s. First is one guest pass
after host creation and fsync, warm is the median of five launches after
three warmups and batch is four reads in one launch including startup.

| Engine and bind | First | Warm | Slowest warm | Batch |
| --- | ---: | ---: | ---: | ---: |
| Wick read-only cache probe | 1,495 | 20,603 | 20,488 | 28,288 |
| Kiri 0.3.2 read-only | 4,472 | 21,025 | 20,919 | 28,470 |
| Wick direct live | 3,393 | 4,844 | 4,732 | 5,664 |

The probe came within 2% of Kiri's warm median in this run. Kiri read
the first pass about three times faster. Wick process CPU over the 13 GiB
fell from 3.05 s for direct reads to 1.51 s in the cache probe. Both
read-only runs observed restored-mtime edits and atomic replacement on
the next launch and denied an append. Direct reads also passed the held
descriptor test. The cache probe requires stable content while open.

With tracing enabled, zero leases produced 15 fills and no cache hits
including reopens in the same container (106,499 project reads). Linux
[fuse_dentry_delete](https://github.com/torvalds/linux/blob/v6.12/fs/fuse/dir.c#L278-L281)
can discard expired names on close. A two-second file lease kept pages on
12 opens. The final trace counted 8,195 project reads and one vnode
invalidation. Enabling [asynchronous readahead](https://github.com/torvalds/linux/blob/v6.12/fs/fuse/file.c)
raised the traced first pass from 1,355 to 1,646 MiB/s in single trials.
The initial fill still took about 8,192 requests per GiB, versus 2,048
for direct I/O. Investigate the guest readahead window before increasing
host queue concurrency.

Use the same setup and fresh paths as the direct probe. Add
`-Dtree-handoff=true` to Wick for a separate trace.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --bind-cache "$work/cache.jsonl" "$work/seed.ext4"
kiri engine start
python3 -B src/wick/harness/parity_bench.py kiri-cache "$HOME/.kiri/run/docker.sock" "$work/kiri-cache.jsonl"
kiri engine stop
```

### First buffered read

The guest used 128 KiB reads despite the 512 KiB request limit. Linux
[FUSE INIT](https://github.com/torvalds/linux/blob/v6.12/fs/fuse/inode.c#L1288-L1314)
caps readahead at the existing backing-device window. PID 1 now adjusts
only the source mount's [read_ahead_kb](https://github.com/torvalds/linux/blob/v6.12/mm/backing-dev.c#L243-L256)
after mounting and before the first launcher. The parity volume profile
defaults to 512 KiB. Use the same cache commands above and add
`-Dwick-readahead-kib=0` before `--` for the original negotiated window.
Overrides accept 4 KiB steps up to 4,096 KiB.

Separate traces with a 512 KiB and a 1,024 KiB window each counted 4,099
project reads for two full transfers plus the small checks. The larger
window gave no consistent advantage. The earlier 128 KiB probe needed
8,195 reads for a single fill plus checks. The worker still stages one
request at a time.

The expanded harness keeps the original first-pass, warm and 13 GiB CPU
intervals intact. It then changes two bytes across a 512 KiB boundary,
restores mtime, times a full reread and checks the bytes. It also writes
and syncs a second 1 GiB file before timing its first guest read in the
same VM. Both files can be in the host cache. Allow 2 GiB of temporary
host storage in addition to the disk seed and image store.

Same M3 Pro and ARM64 Alpine fixture, two vCPUs and 8 GiB. Tracing off.
Wick numbers are medians across three fresh VMs per setting, 512 KiB
first and then the control. Kiri 0.3.2 is one fresh engine run. Warm is
the five-launch median in each VM. Rates are MiB/s.

| Read-only bind | First file | Warm | After edit | Second file | VM CPU seconds |
| --- | ---: | ---: | ---: | ---: | ---: |
| Wick negotiated window | 1,590 | 20,596 | 2,501 | 1,950 | 1.53 |
| Wick 512 KiB | 2,281 | 20,810 | 4,595 | 2,987 | 1.19 |
| Kiri | 4,854 | 19,911 | 4,645 | 3,550 | — |

All runs passed both edit checks, replacement and denied append. The
live control passed the held descriptor check and reached 3,037 MiB/s
first and 4,975 MiB/s warm. The first buffered pass gained 44% but still
trailed direct reads. The faster refill and intermediate second-file rate
suggest measuring page allocation and first access to sparse VM RAM.
These timings cannot attribute that difference to page faults alone.

### First-touch controls

Use the parity setup above. This diagnostic fixes RAM at 2 GiB so the
whole mapping can be touched at a bounded cost. It requires the read-only
cache probe. Ordinary parity runs still use 8 GiB of sparse RAM.

```sh
for mode in sparse host guest both; do
  parity_wick -Dwick-volumes=true -Dwick-fill="$mode" -- zig-out/kernel/Image \
    --bind-cache "$work/fill-$mode.jsonl" "$work/seed.ext4" || exit 1
done
```

The host control reads and writes back one byte per 16 KiB page before
mapping RAM into HVF. The guest control writes one byte per 4 KiB page
in a 1,536 MiB anonymous allocation, then releases it before PID 1 signals
readiness. Linux chooses which physical pages to reuse. This exercises
both host backing and guest translations. It cannot isolate the Linux
allocator or establish which pages the file later occupies.

`storage.bind.boot` reports time from VM setup to PID 1 readiness and
the guest RAM mapping's resident MiB sampled with mincore at that marker.
`storage.bind.first_usage` records CPU seconds and macOS process RSS before
and after the first Docker read. Process RSS includes other mappings and
can exceed configured guest RAM. Use separate fresh VMs for each sample.
The two 1 GiB files can cause eviction in this smaller guest.

M3 Pro, two vCPUs, same Alpine digest as the first buffered read,
512 KiB readahead, tracing off. Five fresh VMs per mode with CPU and
RSS sampling. The first three runs per mode were grouped and the final
two interleaved. Each column is a median. Sum is the median of each
run's setup-to-ready time plus its first 1 GiB Docker read, excluding
intervening image pull and fixture setup. It is a cost comparison,
not a wall-clock measurement of a complete cold start.

| Touch | Ready ms | First read ms | Sum ms | First MiB/s | Refill MiB/s | Ready resident MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Sparse | 299 | 459 | 721 | 2,229 | 4,358 | 54 |
| Host | 420 | 356 | 777 | 2,874 | 5,525 | 1,515 |
| Guest | 761 | 481 | 1,245 | 2,128 | 4,922 | 1,004 |
| Both | 903 | 327 | 1,230 | 3,135 | 5,431 | 1,606 |

The sparse first read ranged from 418 to 910 ms. Host preparation took
the range to 342–400 ms and reduced VM CPU during the 13 GiB read interval
from 1.21 to 0.86 seconds, excluding preparation. Every run saw the host
edits and atomic replacement and rejected the append. Keep sparse startup.
Whole-VM preparation increased the median combined cost and committed
substantially more memory. The refill still outpaced a first read after
both preparations. Profile first-fill page handling and reply publication
separately before considering a smaller, demand-driven optimization.

## First launch and first transfer

Use the parity setup with sparse 8 GiB VMs. Run one engine at a time.
Keep the unprimed command as the end-to-end baseline. The primed probe
times two Docker runs of `sh -ec true` with the same image and read-only
mount before the first read. Neither opens the target file. The JSONL
records these separately as `storage.bind.launch.initial` and
`storage.bind.launch.repeat`. Keep primed and ordinary samples separate.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --bind-cache "$work/plain.jsonl" "$work/seed.ext4"
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --bind-primed "$work/primed.jsonl" "$work/seed.ext4"
# With Kiri running and idle
python3 -B src/wick/harness/parity_bench.py kiri-primed "$HOME/.kiri/run/docker.sock" "$work/kiri-primed.jsonl"
```

M3 Pro, two vCPUs, matching Alpine ARM64 manifest as above. Two runs
per row, tracing off. Wick used disposable stores and the read-only
cache probe. Kiri 0.3.2 restarted with its existing image store.
Launch times include the CLI and removal. Warm rates are medians of
five Docker reads per run. These small samples guide profiling.

| Engine | Initial launch ms | Repeat ms | First GiB ms | Warm MiB/s |
| --- | ---: | ---: | ---: | ---: |
| Wick unprimed | — | — | 440 / 451 | 20,841 / 20,416 |
| Wick primed | 121 / 118 | 28 / 20 | 336 / 356 | 20,793 / 20,702 |
| Kiri primed | 31 / 20 | 22 / 17 | 210 / 217 | 20,216 / 20,233 |

About 100 ms of Wick's first command can be reproduced without reading
the file. The primed first read still trails Kiri. Keep image preparation
and first bind setup separate in the next profile. The launch comparison
does not establish equal image readiness across engines.

Repeat Wick with `-Dtree-handoff=true` and fresh output paths.
`tree read_run` tracks up to eight passes starting at offset zero on a
single node, allowing reordered full replies until open, release or
restart. Use only serial probes with 2,048 full 512 KiB replies per GiB.
The interval spans first submission through last publication. Publication
includes reply copy and queue completion within delivery. Gaps are elapsed
time between requests and cannot be attributed solely to page faults.

In four fresh VMs (ordinary, primed, primed, ordinary), the first transfer
took 309–326 ms, including 97–102 ms of publication and 110–120 ms of
gaps. All twelve passes including refills and second files had 2,048
replies each. Priming mainly changed time outside the transfer.

A discarded experiment touched writable reply pages while the worker
read into staging. Publication fell from 98 to 35 ms but preparation took
84–85 ms and the traced transfer rose from 313 to 337–339 ms. Without
tracing, first reads went from 2,327 / 2,272 to 2,402 / 2,306 MiB/s,
while refills went from 5,182 / 3,805 to 4,320 / 3,772 MiB/s. Keep the
ordinary reply path. Moving work earlier showed no consistent overall gain.

## Cold image preparation

The first-launch probe above uses a fresh host store and guest base after
every restart. Pull completes before the timer starts. The first launch
still has to build a verified archive on the host and extract it once in
the guest. The benchmark now prints the host's `prepared base` timing.

Temporary monotonic timers around individual operations on fresh
VMs showed where the time went for Alpine's 8,942,080-byte tar. The rows
below are individual operations within a launch, in milliseconds.

| Operation | Original | ARM SHA-256 only | ARM SHA-256 and system zlib |
| --- | ---: | ---: | ---: |
| Host archive preparation | 55–60 | 51–53 | 24 |
| Of which gzip decode | 42–44 | 40–44 | 14 |
| Guest root setup | 37–39 | 13–16 | 14 |
| Of which diff ID check | 29–30 | 4.9–5.8 | 5.5 |
| Guest bind preparation | 0.16–0.29 | 0.19–0.28 | 0.16 |

The first two columns each cover two runs. The combined column is one
instrumented run. Device setup and volume
attachment together took under 0.2 ms in each run. Keep the existing
mount path. Wick's guest init now targets Apple Silicon's SHA-256
instructions. The host uses macOS zlib with one output allocation bounded
by the remaining image budget and 32 MiB per layer, plus one overflow
byte. Require one complete gzip member and reject trailing data.
Both host and guest still validate the uncompressed digest.

After removing the temporary timers, five fresh ReleaseSafe VMs alternated
primed and unprimed runs on the same M3 Pro, two CPUs, 8 GiB and Alpine
manifest as above. The three first launches took 64, 59 and 67 ms versus
118–121 ms before. Repeats took 17–19 ms. The two unprimed first GiB
reads took 384 and 390 ms versus 440 and 451 ms. Primed first reads
still took 333–353 ms. The gain comes from cheaper image preparation.
The remaining transfer gap to Kiri is still open. All five probes saw
both edits and the replacement and denied a read-only append.

## First transfer breakdown

Run the [primed control](#first-launch-and-first-transfer) with
`-Dtree-handoff=true`. Compare `tree read_run=0` (first fill) with
`read_run=1` (post-edit refill) and `read_run=2` (second file).
The following fields cover intervals between full reads while the
filesystem worker is idle. The final idle interval is excluded.

- `gap_exits` counts returns from the primary vCPU's HVF run call.
- `gap_run_ns` measures elapsed time in that call, including guest work,
  waits, scheduling and hypervisor activity. It is not a CPU time or
  page fault counter.
- `gap_park_ns` measures kicking and waiting for secondary CPUs after
  those calls. The remainder of `gaps_ns` includes host dispatch and
  submission. The existing `park_ns` covers outstanding requests instead.

M3 Pro, same Alpine fixture, two vCPUs, sparse 8 GiB, ReleaseSafe.
Two fresh VMs per trial. Times are milliseconds from the first submitted
read through the last published reply for 1 GiB, excluding CLI startup.

| Trial | Full replies | First transfer ms |
| --- | ---: | ---: |
| Current 256 descriptors, 512 KiB reads | 2,048 | 309 / 312 |
| 512 descriptors | 2,048 | 304 / 319 |
| 512 descriptors, 1 MiB reads and readahead | 1,024 | 319 / 292 |
| 512 descriptors, 512 KiB reads, 2 MiB readahead | 2,048 | 304 / 337 |
| Worker reads one block ahead into a spare reply | 2,048 | 366 / 358 |
| Secondary polls for its next command up to 512 times | 2,048 | 315 / 317 |
| One vCPU control with `-Dwick-single-cpu=true` | 2,048 | 259 / 266 |

Keep the current transport. The alternative queue, read sizes, polling
and speculative worker were temporary experiments. The spare reply
matched 6,129 and 6,141 requests across three GiB per VM but shifted
work outside the service timer. Gaps grew to 205–219 ms. Reducing
service time alone did not shorten the transfer.

With the current transport, first-fill service took 81 ms and publication
took 96–97 ms. Of the 113–115 ms between requests, the primary spent
97–98 ms inside HVF across 6,141–6,171 exits and 9–12 ms parking peers.
The refill spent 29–30 ms inside HVF across 6,492–6,592 exits. The
second file returned to 94–99 ms. Exit count alone explains little of
the difference. The one-vCPU control also changed guest scheduling.

Repeat with `-Dwick-fill=sparse`, `host` and `both` as in the
[first-touch controls](#first-touch-controls), keeping `--bind-primed`
and tracing enabled. These smaller VMs have 2 GiB of RAM. Each pair
reports the same two launches in order, rounded to milliseconds.

| Preparation | Ready | First transfer | Publication | HVF between requests |
| --- | ---: | ---: | ---: | ---: |
| Sparse | 477 / 251 | 311 / 327 | 99 / 102 | 98 / 102 |
| Host | 469 / 448 | 241 / 237 | 35 / 36 | 103 / 103 |
| Host and guest | 953 / 790 | 268 / 186 | 74 / 44 | 74 / 33 |

Host preparation consistently improved publication while leaving time in
HVF high. Adding guest touches reduced that interval unevenly and cost
more at startup. Linux chooses the pages it reuses. Keep sparse startup.
To separate the cost of accessing newly filled pages from servicing the
queue, compare a guest page-cache fill without copying data to userspace
against ordinary reads, verifying equal FUSE byte counts before comparison.

## Guest copy control

Use the parity setup, with a fresh output path and disposable VM for each
sample. The offline `wick-test` image contains the [ARM64 probe](../src/wick/command_test.zig).
The first two launches prime the image and read-only bind without opening
the test file. Each VM gets a synced GiB made of 1,024 repetitions of the
same deterministic, nonzero 1 MiB block.

```sh
for method in read sendfile; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image \
    --bind-copy "$method" "$work/copy-$method.jsonl" "$work/seed.ext4" || exit 1
done
```

The guest times three passes on one descriptor, rewinding outside the
timer. First use either 1,024 one-MiB reads into a reusable buffer or
`sendfile` to `/dev/null`. Both later passes use ordinary reads. Require
full syscall results and exactly 1,073,741,824 project bytes served across
the entire run before emitting samples. An untimed fourth pass now checks
every byte against the independently generated block. The timer excludes startup,
file creation, opening and shutdown. This is a diagnostic for the guest's
consumer path. It cannot replace the Docker CLI benchmark.

With `-Dtree-handoff=true`, three VMs per method reported 2,048 project
reads for `read` and 2,050 for `sendfile`. The latter included partial
replies, so compare total project bytes instead of requiring a
full-size `read_run`. Across both methods the aggregate READ service time
was 80–83 ms and publication took 92–104 ms, including small staging reads.
The first guest pass took 309–316 ms with `read` and 245–254 ms with
`sendfile`. Both paths still stage host replies and copy them into RAM.

Tracing off, M3 Pro, two CPUs and 8 GiB sparse RAM, ReleaseSafe. Three
fresh VMs per method in S/R/R/S/S/R order. Milliseconds, medians by
column. Total is the median of each VM's three-pass sum.

| First operation | First GiB | Readback | Third pass | Total |
| --- | ---: | ---: | ---: | ---: |
| read | 313 | 205 | 61 | 580 |
| sendfile to /dev/null | 251 | 181 | 52 | 487 |

Skipping userspace delivery saved about 62 ms on the first pass. The
syscalls also change readahead and scheduling, so this does not isolate
the cost of memcpy. The first cached read was slow in both groups even
without a second GiB of filesystem traffic. Investigate guest access to
resident pages and host memory pressure separately. For applications
that require the bytes in userspace, target the earlier copy from host
staging to guest pages. Any direct-placement trial must preserve guest
memory validation, CPU exclusion, reset and shutdown ordering.

## Direct placement into guest pages

Use the same read-only project and parity setup. The offline `vector`
control uses ordinary guest reads. The Alpine `--bind-vector` control
includes the same two empty launches and visibility checks as
`--bind-primed`. Use fresh output paths.

```sh
for method in read vector; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image \
    --bind-copy "$method" "$work/place-$method.jsonl" "$work/seed.ext4" || exit 1
done
for method in primed vector; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image \
    "--bind-$method" "$work/alpine-$method.jsonl" "$work/seed.ext4" || exit 1
done
```

The [worker](../src/wisp/virtio/FsWorker.zig) snapshots a full 512 KiB READ
while all CPUs are parked. The [export](../src/wick/host/Export.zig) uses macOS
`preadv` to place file contents into 128 validated guest pages.
The 16-byte FUSE reply header still uses staging. See the
[ownership rules](NOTES.md#direct-placement-probe). The original experiment below used
an opt-in read-only cache. Live placement now runs independently.

M3 Pro, ReleaseSafe, two CPUs, sparse 8 GiB per fresh VM. Temporary
synchronous controls with tracing took 355–398 ms staged and 329–381 ms
vectored per first GiB. Running the vectored read concurrently with guest
execution took 237–270 ms. The synchronous controls were removed.

Tracing off, offline V/R/R/V/V/R order, three samples per path before
adding the untimed verification pass. Column medians in milliseconds,
including the median of each run's three-pass sum. The vector probe
requires exactly one GiB of direct placement and the baseline requires zero.

| Host path | First GiB | Readback | Third pass | Total |
| --- | ---: | ---: | ---: | ---: |
| Staged | 322 | 195 | 51 | 568 |
| Vectored | 258 | 228 | 99 | 585 |

The first pass improved by 20%. Cached reads varied enough to erase the
gain across these short runs. Neither later pass needed more FUSE reads.
Measure residency and scheduling before attributing that variance to I/O.

Alpine Docker CLI runs, tracing off, staged/vector/vector/staged order.
Rates in MiB/s. Each warm figure is the median of five reads.

| Path | First GiB | Warm | Post-edit | Second file | CPU seconds per 13 GiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Staged | 2,941 | 20,802 | 4,617 | 2,941 | 1.05 |
| Vectored | 3,870 | 20,098 | 4,789 | 3,746 | 1.05 |
| Vectored | 3,710 | 20,401 | 4,400 | 3,391 | 1.16 |
| Staged | 3,012 | 20,111 | 4,266 | 3,081 | 1.09 |

Both vector runs placed exactly three GiB directly. All four saw both
edits and replacement and denied append. The first GiB still trails
the earlier primed Kiri samples of 4,717–4,878 MiB/s.

### Live placement controls

With the parity helper and seed above, use a fresh output for every run.

```sh
for method in read staged delay; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image \
    "--bind-$method" "$work/live-$method.jsonl" "$work/seed.ext4" || exit 1
done
```

Live/staged/live/staged, 8 GiB. Throughput in MiB/s, warm median of five.
Both live runs placed exactly 13 GiB. Host edits, reopen and replacement
checks passed. The live path keeps guest caching disabled.

| Path | First GiB | Warm | Four reads in one container | CPU seconds per 13 GiB |
| --- | ---: | ---: | ---: | ---: |
| Live | 4595 | 5732 | 6434 | 2.57 |
| Staged | 4398 | 5087 | 5375 | 2.95 |
| Live | 4960 | 5929 | 6686 | 2.54 |
| Staged | 4209 | 5043 | 5575 | 2.93 |

The delay probe sleeps 750 ms once inside an eligible host read. A
second detached Alpine container must complete an inline exec between
the worker's begin and end markers. The reader copies 2 MiB back to
the writable mount for byte comparison. Initially sibling exec took
767 ms because it reopened launch settings on the same filesystem.
Keeping a bounded settings record per live slot cut this to 47.5 and
49.3 ms. The second run also verified staged exec after release.
Commands requiring staged data can still wait on the filesystem.

Repeated the offline cached control in vector/read/read/vector order
with tracing disabled, then again with `-Dwick-fill=sparse` for 2 GiB.
Each VM served exactly one GiB via FUSE and verified the data. Times
in ms, two samples per cell in execution order.

| RAM | Path | First | Readback | Third |
| --- | --- | ---: | ---: | ---: |
| 8 GiB | Staged | 300, 299 | 195, 185 | 46, 46 |
| 8 GiB | Vector | 238, 234 | 189, 188 | 31, 48 |
| 2 GiB | Staged | 302, 294 | 190, 197 | 62, 55 |
| 2 GiB | Vector | 228, 234 | 187, 192 | 35, 47 |

The earlier vector-specific reread penalty did not repeat at either
size. The second pass remains much slower than the third on both paths.
Neither invokes the host filesystem again. These runs cannot distinguish
guest memory behavior from host scheduling or page residency.

## Held descriptor invalidation

The read-only `--bind-auto` probe requests `FUSE_AUTO_INVAL_DATA` alongside
asynchronous readahead and vectored placement. File attributes expire
immediately. Linux 6.12.121 [fuse_cache_read_iter](https://github.com/gregkh/linux/blob/v6.12.121/fs/fuse/file.c)
revalidates before buffered reads. [fuse_change_attributes_i](https://github.com/gregkh/linux/blob/v6.12.121/fs/fuse/inode.c)
invalidates for a change in size or mtime. The separate [test kernel](KERNEL.md#change-time-experiment)
also compares ctime. Both expose the host timestamps unchanged.

Use the parity setup above. The stock command is a negative control.
It reports `storage.bind.held.restored` as stale and exits unsuccessfully
if the guest returns the old byte. Keep the raw files local.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image \
  --bind-auto "$work/stock.jsonl" "$work/seed.ext4"
for method in auto vector; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel-ctime/Image \
    "--bind-$method" "$work/ctime-$method.jsonl" "$work/seed.ext4" || exit 1
done
```

Fresh 2-vCPU, 8 GiB VMs, M3 Pro ReleaseSafe. Two empty launches
precede the transfer. Warm MiB/s is the median of five 1 GiB reads
with 1 MiB requests. The last three rows ran in order on the same
experimental kernel build after stopping the kernel builder.

| Kernel and policy | First MiB/s | Warm MiB/s | CPU s per 13 GiB | Restored mtime while open |
| --- | ---: | ---: | ---: | --- |
| Stock auto | 3342 | 11595 | 1.77 | stale |
| Change time auto | 3413 | 11403 | 1.76 | fresh |
| Change time vector | 3891 | 20848 | 1.03 | stable input only, untested |
| Change time auto | 3510 | 11673 | 1.83 | fresh |

A detached reader consumes the first byte from each of four files and
signals readiness in guest-local storage. After the host edits the files
and creates a marker, the reader consumes the next byte on each original
descriptor. Ordinary overwrite, truncation to the current offset, old
inode after atomic replacement and subsequent reopens passed on both
kernels. Only the experimental kernel saw the same-size restored-mtime
overwrite through the original descriptor.

Both paths placed three GiB directly across the initial fill, refill
and second file. Automatic validation cost roughly one GETATTR per MiB,
with 15,497 total including the extra held-file test. The stable-input
control recorded 95 without that test. The throughput gap is consistent
with metadata round trips on cache hits. Avoid attributing the entire
difference to host stat time alone.

Keep this read-only and experimental. A ctime comparison cannot distinguish
two changes with identical timestamp tuples. The test orders edits between
reads and does not establish coherence during a fill, for mapped pages,
or across grant revocation. Guest writes and concurrent bind clients
need separate validation.

## Shared read validation

M3 Pro, 2 CPUs, 8 GiB, Docker 29.10.2, Wick ReleaseSafe and Kiri 0.3.2.
Both engines ran the same primed read-only Alpine workload with a
1 GiB input and 1 MiB reads. Warm throughput is the median of five samples.
Each row used a fresh VM. The three Wick runs used the same
[experimental kernel](KERNEL.md#shared-generation-experiment) with
different host policies. The kernel builder was stopped before timing.

| Policy | First MiB/s | Warm MiB/s | Slow tail MiB/s | GETATTR | CPU s per 13 GiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Generation, 1 ms | 3899 | 21324 | 21089 | 1257 | 0.99 |
| Per-read validation | 3466 | 11702 | 11578 | 15497 | 1.74 |
| Generation, 1 ms | 3954 | 21218 | 19933 | 1389 | 1.08 |
| Kiri | 5468 | 20239 | 20036 | — | — |
| Kiri | 3420 | 20356 | 19812 | — | — |

GETATTR counts cover the entire probe including visibility checks.
Both generation runs ended on generation 13 and closed grant 38.
Warm medians slightly exceeded Kiri in this sample. First reads varied
and the small sample does not establish a general performance lead.

All three Wick runs passed the [held file checks](#held-descriptor-invalidation).
Both Kiri runs returned the original second byte after ordinary overwrite,
restored-mtime overwrite and truncation. Both preserved the old inode on
replacement. The immediate reopen also missed the restored-mtime change.
The separate cross-container edit and replacement checks passed.

In the fault controls a 250 ms publication delay without expiry reproduced
all three stale held reads. Adding the 1 ms expiry passed the same test.
Disabling the watcher on its first event also passed with expiry turned off,
exercising zero-generation fallback. The guest polls for the host marker
at 20 ms intervals. These are ordered visibility tests with scheduling
delays, not a measurement of worst-case propagation or a guarantee that
reads inside the 1 ms interval are fresh.

Use the parity helper, fresh scratch directory and seed above. Run Kiri
separately on its explicit socket. The unbounded control and Kiri checks
exit unsuccessfully when they detect stale bytes. Inspect their JSONL
records even when the command fails.

```sh
image=zig-out/kernel-generation/Image
for mode in generation auto delayed loss; do
  parity_wick -Dwick-volumes=true -- "$image" "--bind-$mode" \
    "$work/$mode.jsonl" "$work/seed.ext4" || exit 1
done
parity_wick -Dwick-volumes=true -- "$image" --bind-unbounded \
  "$work/unbounded.jsonl" "$work/seed.ext4"
python3 -B src/wick/harness/parity_bench.py kiri-held "$HOME/.kiri/run/docker.sock" "$work/kiri-held.jsonl"
```

## Ordered host edits

The [offline race probe](../src/wick/harness/bind_race.zig) holds three 4 KiB files
open. The host writes a monotonically increasing byte to each file and
only then extends a separate marker to that version. It requests a
700 µs sleep between versions. The guest repeatedly stats the marker
and reads the data. A byte below the observed marker is stale. A newer
byte is legal. Ordinary pread and sendfile to a pipe use separate inodes.
The mapping probe reads an independent inode with MAP_SHARED. The guest
rejects late starts and the harness requires at least 150 of 200 versions.
The marker adds a metadata round trip. These samples cannot establish
a worst-case delay or cover arbitrary host write patterns.

Before the guest guard, the shared mapping returned the original byte
on all 200 observations in each of three normal generation runs. It
was still stale after a 10 ms wait. The experimental generation kernel
now rejects buffered mmap under automatic invalidation with ENODEV.
It routes splice reads through the validated reader. The ordinary direct
control already refused MAP_SHARED.

| Policy | Versions observed | Stale pread | Stale sendfile |
| --- | ---: | ---: | ---: |
| Direct | 200 | 0 | 0 |
| Per-read GETATTR | 200 | 0 | 0 |
| Async generation, 1 ms | 200 | 0 | 0 |
| Async, notification delayed 250 ms | 200 | 177 | 98 |
| Watch loss | 200 | 0 | 0 |
| Poll completion, four runs | 800 | 0 | 0 |
| Poll completion, 250 ms stall, three runs | 600 | 0 | 0 |

The delayed async control failed as intended. Its longest measured
retry interval after a stale read was 945 µs. This measures time from
detection until the required version or newer became visible. Each
validation mode still depends on host metadata and event semantics.
A read lease request on an isolated local file returned EPERM on this
host even outside the sandbox.

### Polling cost

M3 Pro, two CPUs, 8 GiB, ReleaseSafe, same generation kernel and primed
read-only Alpine protocol as above. Each row is a fresh VM in execution
order. Warm and tail are median and minimum of five reads in MiB/s.

| Mode | First | Warm | Tail | GETATTR | CPU s per 13 GiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fence | 3763 | 19576 | 19359 | 1385 | 1.87 |
| Auto | 3521 | 11562 | 11425 | 15497 | 1.84 |
| Generation | 3575 | 19201 | 18862 | 1437 | 1.18 |
| Fence | 3499 | 18407 | 14657 | 1589 | 2.17 |

An initial zero-timeout kevent implementation returned to GETATTR on
almost every read. A local empty-queue control took about 12 µs per
call versus 0.14 µs for kevent64 with KEVENT_FLAG_IMMEDIATE. The latter
enabled the guest to observe two polls inside its 3 µs budget. Each
fence VM still completed roughly eight million polls. Keep this a CPU
cost experiment. See [publication order](NOTES.md#shared-read-validation).

Use fresh output names and the parity helper and seed above. The race
probe uses a local fixture. The throughput probe pulls Alpine.

```sh
image=zig-out/kernel-generation/Image
for mode in direct auto generation loss fence stalled; do
  parity_wick -Dwick-volumes=true -- "$image" --bind-race "$mode" \
    "$work/race-$mode.jsonl" "$work/seed.ext4" || exit 1
done
parity_wick -Dwick-volumes=true -- "$image" --bind-fence \
  "$work/fence.jsonl" "$work/seed.ext4"
# Negative control. A stale observation produces a nonzero exit.
parity_wick -Dwick-volumes=true -- "$image" --bind-race delayed \
  "$work/race-delayed.jsonl" "$work/seed.ext4"
```

### Demand-driven validation

The [paired guest and host](NOTES.md#shared-read-validation) perform one
immediate queue check per possible hit. The first implementation parked
both vCPUs on the request and reached 15,037 and 15,449 MiB/s warm.
Servicing the register on the requesting vCPU gave the results below.

Same M3 Pro, 2 vCPUs, 8 GiB, ReleaseSafe, primed Alpine procedure.
Rows are fresh VMs in order. Throughput is MiB/s, with median and
minimum of five warm reads. CPU covers 13 GiB. Counts cover the whole
probe including visibility checks.

| Mode | First | Warm | Tail | CPU seconds | Requests or completed polls |
| --- | ---: | ---: | ---: | ---: | ---: |
| Demand | 3509 | 17933 | 17151 | 1.15 | 14113 |
| Async generation | 3901 | 20679 | 20483 | 1.11 | — |
| Poll fence | 3649 | 19284 | 18897 | 2.20 | 9470379 |
| Demand | 3497 | 17705 | 16544 | 1.23 | 14025 |

Ordered pwrite edits produced zero stale pread or sendfile results in
595 observed versions over three demand runs. Disabling validation on
request eight also passed 200 observations. The guest refused mmap.

The `-mapped` suffix changes the **host writer**. It stores through
shared writable mappings, verifies each byte by host pread and only
then publishes the marker. The guest skips retries so permanently stale
data cannot stall sampling. Direct reads passed 386 observations over
two runs. Demand missed all 400 observations across two runs on both
read paths. Poll fence and per-read GETATTR each missed 200 of 200.
All three buffered modes still read zero after the final 10 ms wait.
A separate local file retained identical size, mtime and ctime across
200 mapped edits. Even advancing the export generation cannot force
Linux to discard pages when attributes compare equal. Read-only guest
access gives no guarantee about host writers.

Use the same helper, image and seed as above with fresh output names.

```sh
parity_wick -Dwick-volumes=true -- "$image" --bind-demand \
  "$work/demand.jsonl" "$work/seed.ext4"
for mode in demand demand-loss direct-mapped; do
  parity_wick -Dwick-volumes=true -- "$image" --bind-race "$mode" \
    "$work/race-$mode.jsonl" "$work/seed.ext4" || exit 1
done
# Negative control. Also reproducible with auto-mapped and fence-mapped.
parity_wick -Dwick-volumes=true -- "$image" --bind-race demand-mapped \
  "$work/race-demand-mapped.jsonl" "$work/seed.ext4"
```

### Balanced read-only binds

Two fresh VMs per engine, 2 vCPUs and 8 GiB, ReleaseSafe Wick and Kiri
0.3.3. Each primed Alpine run reads a 1 GiB host file with 1 MiB dd
requests on a read-only bind. Warm is the median of five separate runs
after three warmups. Batch and sustained run four and eighty passes
respectively inside one container. All values are MiB/s. This isolates
read-only binds from the writable Docker parity workload.

| Engine | First | Warm | Warm minimum | Batch | Sustained | After edit |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Wick | 3868 | 19052 | 17914 | 20977 | 22485 | 4137 |
| Wick | 3242 | 18475 | 4435 | 20727 | 23321 | 4105 |
| Kiri | 4722 | 19905 | 18693 | 26992 | 31387 | 4174 |
| Kiri | 4569 | 18220 | 16751 | 26835 | 29674 | 4552 |

The warm medians overlap. Wick averaged 25% less throughput over 80 GiB.
The one-second expiry can put a full refill on a single read. Inspect
the minimum as well as the median. Both Wick runs passed held overwrite,
restored mtime, truncation, rename and reopen. Both Kiri runs missed the
first three and returned stale restored contents on reopen.

For bulk visibility, prime 1 MiB, change byte zero on the host, then read
the whole MiB from offset zero on two already-open descriptors, once
after the marker and again after sleeping 1.1 s. A restored-time pwrite
was immediately visible on both Wick runs and one Kiri run. The other
Kiri run missed both observations. A store through an already dirty host
mapping was initially stale on both engines. Only Wick saw the new byte
on the second observation in both runs. Record the first miss even when
the delayed check passes. Injecting watcher loss at request eight made
both edits immediately visible on Wick through direct fallback.

Small pread and sendfile checks had zero stale observations across
188 ordinary and 199 mapped versions with zero validation traps. The
direct override passed 200 mapped versions and the stock image passed
198. The managed control passed 199 with explicit publication.

Use the parity setup above. The Kiri command exits unsuccessfully on
stale data after recording all probes. The balanced command uses
`project-ro` and verifies guest requests and actual host byte counts.

```sh
zig build kernel-generation -Dkernel-context=colima-wisp-kernel
image=zig-out/kernel-generation/Image
for mode in balanced balanced-loss; do
  parity_wick -Dwick-volumes=true -- "$image" "--bind-$mode" "$work/$mode.jsonl" "$work/seed.ext4"
done
for mode in balanced balanced-mapped strict-mapped managed-mapped; do
  parity_wick -Dwick-volumes=true -- "$image" --bind-race "$mode" "$work/race-$mode.jsonl" "$work/seed.ext4"
done
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --bind-race stock-mapped "$work/stock.jsonl" "$work/seed.ext4"
kiri engine start
python3 -B src/wick/harness/parity_bench.py kiri-balanced "$HOME/.kiri/run/docker.sock" "$work/kiri-balanced.jsonl"
kiri engine stop
```

### Writable bind refill breakdown

December 18, 2026. Use the [matrix setup](#reproduce) with the paired
image and ordinary writable project. The offline ARM64 fixture reads
a synced nonzero 1 GiB file in 1 MiB requests. Each fresh VM starts with
one cold launch. Seven more launches follow, each after 1.1 s idle.
Guest timers exclude Docker, OPEN and startup. The first MiB includes
invalidation, metadata, scheduling and copying. It gives an upper bound
on synchronous invalidation in that read. Total includes the first MiB.
Warm is the second immediate readback. A fourth pass checks every byte.
Vector comparison keeps the size-optimized verifier from dominating the
one-second lifetime. Reject runs unless one initial OPEN fill, seven
retained opens, 32,768 validation requests and exactly 8 GiB of project
traffic are observed.

```sh
for window in 512 2048; do
  parity_wick -Dwick-volumes=true -Dwick-readahead-kib="$window" -- \
    zig-out/kernel-generation/Image --bind-refill "$work/refill-$window.jsonl" "$work/seed.ext4"
done
```

M3 Pro, two vCPUs and 8 GiB, ReleaseSafe. Times in ms. Each column
after cold is an independent median over seven expired launches.

| Window KiB | Cold first MiB | Expired first MiB | Remaining 1023 MiB | Total | Warm |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 512 | 0.49 | 25.51 | 312.17 | 339.38 | 36.90 |
| 512 repeat | 0.39 | 19.92 | 233.72 | 254.63 | 40.54 |
| 2048 | 0.33 | 19.22 | 267.16 | 288.82 | 40.12 |

Keep 512 KiB. Both windows issued 16,384 FUSE reads in the accepted
runs. Three additional 2048 KiB trials with the vector verifier fetched
more than 8 GiB and failed the traffic check. One first pass took 3 s,
long enough to expire again during transfer. Host load varied considerably.
The data cannot establish a window-size advantage.

The first request accounts for about 8% of the default median refill.
Even eliminating that cost leaves over 230 ms of sequential work per GiB.
Prioritize reducing the bytes refetched after silent expiry. A candidate
must detect mapped edits throughout the file, including untouched ranges
between sampled positions. Keep the one-second bound and test explicit
write invalidations separately.

### Read-only refill latency

Use the balanced command above. After the unchanged 80 GiB sustained
loop the harness times 60 more one-GiB reads in separate containers.
Each duration includes Docker CLI startup, launch and teardown. The
aggregate rate divides 60 GiB by the sum of those durations. Each row
uses a fresh Wick VM on the same host with 2 vCPUs and 8 GiB. Throughput
is MiB/s. The final three columns are milliseconds across 60 launches.

| Expiry | Warm (5) | Sustained | Aggregate | Median | p95 | Max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Whole inode | 18257 | 23020 | 13867 | 57.1 | 243.9 | 258.0 |
| Whole inode | 15474 | 21485 | 13988 | 57.2 | 182.0 | 253.6 |
| Whole inode, final control | 18418 | 22420 | 13187 | 59.6 | 252.0 | 270.3 |
| Eight regions | 11857 | 20536 | 14109 | 65.7 | 105.3 | 117.5 |
| Eight regions | 13538 | 18940 | 12704 | 63.8 | 145.8 | 162.9 |
| Four regions | 9705 | 20482 | 14083 | 58.4 | 119.3 | 138.1 |
| Four regions | 11944 | 21169 | 14006 | 58.0 | 157.7 | 177.5 |
| Two regions | 15860 | 20300 | 12612 | 61.0 | 183.1 | 219.0 |
| Two regions | 15811 | 21317 | 14134 | 57.8 | 163.3 | 172.9 |
| Two regions | 15878 | 21402 | 14083 | 56.9 | 169.4 | 185.2 |

The trials split the first GiB evenly with the final range covering the
rest of the file. Each region expired one second after refresh. Initial
deadlines started at one second and decreased by 62.5 ms per region
for eight and four regions, or 125 ms for two. A generation change still
invalidated the whole inode. The variable was timing of silent-write
revalidation. More regions moved stalls into the short warm sample.
The long loop and 60 launches show how often a user pays for refills.

Keep whole-inode expiry. Two regions cut the worst observed launch from
270 to 219 ms, but 24 of 180 launches took over 150 ms versus 16 of 180
for the control. Averaging the three runs per policy, sustained throughput
fell from 22,308 to 21,006 MiB/s and repeated launch throughput stayed
near 13,600 MiB/s. The final whole-inode control still reached 22,420 MiB/s
sustained. The host served about 12 GiB across each full control run and
12–12.5 GiB with two regions. Splitting expiry spread the cost across
launches without reducing the amount of data fetched.

The extended balanced fixture also primes two 3 MiB reads on a sparse
file, crossing 512 MiB and starting at 1074 MiB. Host stores on already
dirty mappings change bytes on both sides of the boundary and in the
distant range. All three two-region runs and the final control saw all
three new bytes after 1.1 seconds. The immediate single-MiB mapped
check remained stale. Keep this case when changing expiry or refill.

### Unrelated bind edits

Run the [balanced command](#balanced-read-only-binds) with the paired
kernel. After the 80 GiB loop, prime a small file and the existing 1 GiB
input. Before each of eight timed reads, overwrite the small file in
place and verify the new version in a separate container. Time only the
unchanged GiB read including container launch. The neighbor rate divides
8 GiB by the sum of the eight durations. Each row uses a fresh VM,
2 vCPUs, 8 GiB and ReleaseSafe. The control used the host and kernel
from fea5d80 with this same Python fixture.

| Validation scope | Neighbor MiB/s | Warm MiB/s | Sustained MiB/s | Host placement GiB |
| --- | ---: | ---: | ---: | ---: |
| Whole export | 4043 | 18593 | 23117 | 19.02 |
| Whole export | 4099 | 18556 | 23239 | 19.86 |
| Whole export, repeat | 4058 | 18651 | 22744 | 19.47 |
| Node buckets | 11906 | 16505 | 19728 | 13.02 |
| Node buckets | 11958 | 15787 | 19374 | 13.02 |
| Node buckets, repeat | 12879 | 18637 | 23316 | 12.02 |

The repeats ran back to back after the first four runs. Mean throughput
after unrelated edits rose from 4,067 to 12,248 MiB/s. Host placement
covers the entire fixture, including the 80 GiB loop, 60 launches and
visibility probes. The reduction is consistent with avoiding repeated
full-file transfers. The one-second deadline can still force a refill
during the eight reads. Unchanged-file throughput varied. Sustained
rates averaged 23,033 versus 20,806 MiB/s and the final pair reversed
the difference. Recheck under controlled host load before attributing
the difference to validation cost.

The [balanced reader](NOTES.md#balanced-live-binds) still observed
ordinary edits on held files. Mapped edits were stale on the immediate
bulk read and visible after 1.1 seconds. The small pread and sendfile
probes saw 200 versions each for ordinary and mapped edits without a
stale byte. The managed control saw 200 mapped versions. Injecting
watcher loss on validation eight switched both bulk probes to fresh
direct reads. Host tests cover collisions and multiple events in a batch.

### Cooperative generation cache

Apple Silicon, ReleaseSafe, 2 vCPUs, 8 GiB, paired generation kernel.
The [publisher](NOTES.md#cooperative-generation-cache) acknowledges
completed batches before the harness advances the marker. The final
offline runs saw all 200 markers each. Times include the Python socket
round trip, excluding the edits and any subsequent guest refill.

| Host writer | Median ack µs | p95 µs | Stale pread | Stale splice |
| --- | ---: | ---: | ---: | ---: |
| pwrite | 13.46 | 20.08 | 0/200 | 0/200 |
| shared mapping | 13.33 | 33.25 | 0/200 | 0/200 |

Both reached generation 201 with zero watcher polls. The guest denied
buffered mmap with ENODEV. The primed Alpine run verified restored
timestamps, truncation, old handles across rename, reopen, read-only
access and failure of both cached and fresh reads after publisher loss.

| 1 GiB read | MiB/s |
| --- | ---: |
| First | 3,848 |
| Warm median of five launches | 19,772 |
| Slowest warm launch | 19,566 |
| Four reads in one launch | 27,354 |
| Full read after edit | 4,488 |

VM CPU time was 1.13 s for 13 GiB. The first two development runs
measured 19,075 and 19,927 MiB/s warm medians. Warm throughput is in
the range of earlier Kiri samples under different writer guarantees.
Any publication forces every accessed inode to revalidate and discard
its pages on next read, including files untouched by that batch.
Keep ordinary mounts direct. No concurrent reader stress or general
host write interception is claimed.

Use the parity helper and disposable seed above with fresh outputs.

```sh
image=zig-out/kernel-generation/Image
for mode in managed managed-mapped; do
  parity_wick -Dwick-volumes=true -- "$image" --bind-race "$mode" \
    "$work/race-$mode.jsonl" "$work/seed.ext4" || exit 1
done
parity_wick -Dwick-volumes=true -- "$image" --bind-managed \
  "$work/managed.jsonl" "$work/seed.ext4"
```

### Read-only project snapshots

M3 Pro, 2 vCPUs, 8 GiB, ReleaseSafe, stock kernel, primed Alpine.
Each row uses a new VM. First, warm median and slowest warm read
are in MiB/s. Capture measures the private tree creation and cloning
before boot, excluding fixture setup. CPU covers the 13 GiB read phase.

| Mode | Capture ms | First | Warm | Tail | CPU seconds |
| --- | ---: | ---: | ---: | ---: | ---: |
| Buffered vector | — | 3836 | 20192 | 17944 | 1.02 |
| Snapshot | 0.369 | 3021 | 20558 | 19944 | 1.15 |
| Snapshot | 0.435 | 2773 | 19341 | 18157 | 1.21 |
| Buffered vector | — | 3492 | 20837 | 19420 | 1.09 |
| Snapshot | 0.379 | 2724 | 20137 | 18861 | 1.19 |
| Snapshot | 1.152 | 2725 | 16732 | 16057 | 1.20 |

Three snapshot runs approached the buffered control on warm reads.
The fourth was slower.
The slower first read includes a different host cache state. Vector
reads a freshly written file. Snapshot reads its APFS clone after a
mapped edit to the original. These measurements predate read-ahead.
Use the plain snapshot control to reproduce them.

The probe dirties the source through mmap before the first guest read,
deletes a nested input, adds a file, then truncates and replaces the
original. It checks the original bytes and length, read-only enforcement,
one GiB plus eight bytes of total virtiofs data and cleanup on shutdown.
Use the parity helper and disposable seed above.

```sh
for mode in snapshot-plain vector; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image "--bind-$mode" \
    "$work/stock-$mode.jsonl" "$work/seed.ext4" || exit 1
done
```

### Snapshot read-ahead

Same stock guest and hardware as above. Four fresh VMs per mode,
including two prototype and two final runs. First is the median time
for one 1 GiB guest read after priming Alpine. Warm is the range of
per-VM medians. Capture plus first sums those two phases per VM before
taking the median. It excludes VM boot, image setup and launch priming.

| Snapshot | First ms | Capture plus first ms | First MiB/s range | Warm MiB/s range | CPU s per 13 GiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Plain | 350.2 | 350.6 | 2772–2996 | 20117–20487 | 1.17–1.28 |
| Rolling hints | 301.1 | 301.8 | 3288–3451 | 20107–20358 | 1.12–1.25 |

The [snapshot worker](NOTES.md#read-only-project-snapshots) issued
2040–2043 successful hints during each hinted probe. Snapshot data
served through virtiofs remained exactly 1 GiB plus eight bytes.
The guest observed the captured bytes through source mutation and
replacement. Ordinary live project mounts never request hints.

The warm control reads the clone twice and then the source directly
on macOS using a reusable 512 KiB buffer. Across three VMs the first
clone pass took 181–196 ms, repeat 64–75 ms and source 58–70 ms.
The subsequent unhinted guest read took 274–310 ms. Counting just the
first host pass and the guest read already costs 460–491 ms. Keep
whole-file warming as a diagnostic. These timings show a first-touch
penalty on the host without isolating APFS internals or physical I/O.

The many-file variant adds 40 directories of 100 distinct 4 KiB files.
It verifies every small clone on the host outside the capture timer.
The guest still exercises the original large-file workload. Capture
of 4043 entries took 368 and 361 ms in two initial unhinted runs and
360 ms with hints enabled. Hints start after capture. That last run
spent 641 ms on capture plus first read. Treat the tree size as a
constraint on when to choose snapshots, especially for short jobs.

Use fresh output names with the parity helper and disposable seed.

```sh
for mode in snapshot-plain snapshot snapshot-warm snapshot-many; do
  parity_wick -Dwick-volumes=true -- zig-out/kernel/Image "--bind-$mode" \
    "$work/clone-$mode.jsonl" "$work/seed.ext4" || exit 1
done
```

## Managed snapshot publication

Three runs on Apple Silicon with the stock guest, two vCPUs and 8 GiB.
Each run starts four successive VMs with the same disposable store and
4,043-entry fixture. The timer covers the Zig claim and preparation of
the private tree. It excludes creating the edit list, VM boot, guest
reads, verification and teardown.

| Input batch | Median ms | Range ms |
| --- | ---: | ---: |
| Fresh capture | 412.485 | 365.097–421.242 |
| No changes | 0.151 | 0.147–0.176 |
| One mapped edit | 0.352 | 0.332–0.359 |
| 100 replacements | 21.977 | 18.339–24.129 |

Each VM launches two Alpine containers. Both check the large file
prefix and compare the full SHA-256 of the concatenated 4,000 small
files inside Linux to stay within the 24-byte output limit. On reuse
the writer changes a live file between launches without publishing.
Both containers must still read the same generation. The host also
compares each private file individually. This measures the benefit of
a complete writer-supplied change set on a fixed tree. Arbitrary host
writers and live Docker binds remain outside this experiment.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --bind-publication \
  "$work/publication.jsonl" "$work/seed.ext4"
```

## Workspace batch recovery

The same `--bind-publication` command now runs eight successive VMs.
The supervisor supplies [declared batches](WORKSPACES.md#managed-snapshot-batches).
The final local run measured these preparation times on the fixture
above. The timer starts after Wick parses and sorts the records.

| Generation | Scenario | Rebuilt | ms |
| --- | --- | --- | ---: |
| 1 | Initial | Yes | 396.086 |
| 2 | Unchanged | No | 0.155 |
| 3 | One mapped edit | No | 0.405 |
| 4 | 100 replacements | No | 20.243 |
| 5 | One of two records dropped | Yes | 554.751 |
| 6 | Replacement followed by rename | Yes | 560.076 |
| 7 | Missing history after mapped edit | Yes | 534.409 |
| 8 | Unchanged after recovery | No | 0.146 |

Recovery includes deleting the old private tree. Both containers per
boot verified the large file prefix and the combined small-file digest.
Generations 2–6 include an unpublished write between the two reads.
The host checked each small clone. This single run tests recovery
behavior and gives no tail latency estimate.

## Snapshot change discovery

Repeat the 4,043-entry fixture with no change records. Use a fresh
output path for each run.

```sh
parity_wick -Dwick-volumes=true -- zig-out/kernel/Image --bind-discovery \
  "$work/discovery.jsonl" "$work/seed.ext4"
```

Three completed runs on Apple Silicon with the stock guest, two vCPUs
and 8 GiB. Each row measures preparation before boot. Each VM runs two
Alpine containers checking the large file prefix and the combined digest
of all 4,000 package files. The host verifies each package clone and
checks the clone and reuse counts. The mapped edit restores mtime.
One earlier attempt lost the Docker socket before the first pull and
produced no samples.

| Scenario | Median ms | Range ms | Files recloned |
| --- | ---: | ---: | ---: |
| Initial capture | 358.92 | 355.01–372.46 | 4002 |
| Unchanged | 157.42 | 156.59–158.33 | 1 |
| One mapped edit | 156.68 | 156.60–158.31 | 2 |
| 100 atomic replacements | 170.66 | 169.49–173.60 | 101 |
| Replacement and rename | 621.58 | 609.83–627.39 | Full rebuild |
| Changed 1 GiB prefix | 159.19 | 156.48–159.37 | 1 |
| Unchanged after recovery | 157.89 | 154.33–162.16 | 1 |

[Discovery](WORKSPACES.md#snapshot-change-discovery) saved 56% of
initial capture time on an unchanged tree. The 1 GiB input always
gets a fresh clone. Every scan still opens the small files on both
sides. A trusted writer supplying an empty batch took 0.151 ms in
the earlier publication runs. A rename costs more than initial
capture because the scan discards the old tree before recapturing.
These results apply to paused writers and exclude boot and guest reads.

## Attached lifecycle

The [native macOS client](../src/wick/client.zig) targets a running Wick
`serve` socket. Set `DOCKER_HOST` to its printed `unix://` address.
The supported command is `wick run --rm --network none IMAGE [COMMAND...]`.
It pulls a missing official image, attaches stdout and stderr and returns
the guest status. Wick's existing limits apply, including no stdin,
one short line per stream and five seconds for the guest process.
No Docker executable is used by this client. Docker remains a benchmark
control. Both clients use the same server, image and guest isolation.

[The probe](../src/wick/harness/lifecycle_bench.py) measures warm `alpine true`
with two vCPUs and 8 GiB. Unlike `api.lifecycle` in the matrix, it
creates an attached container, upgrades the stream and registers a
removal waiter before starting. It measures through EOF and exit status.
Phase times are client observations. The start response can precede
guest dispatch. Completion includes remaining launch, execution and
teardown. Keep these samples separate from the detached API series.

| Traced comparison, ms | Original median / p95 | pidfd median / p95 |
| --- | ---: | ---: |
| Attached API | 3.85 / 4.34 | 2.41 / 2.94 |
| Docker CLI through Python | 19.16 / 20.58 | 17.67 / 18.91 |

With both output pipes closed, 59 of 66 runs slept before reaping,
spending 77.18 ms asleep in total. In the paired rerun all 66 took the
pidfd path for 1.28 ms total. Median completion fell from 2.46 to 1.11 ms.
The trace includes warmups. Use `-Dwick-lifecycle=true` to emit WLI
(completed images), WLL (late exits) and WLU (microseconds waiting for
late exits) at shutdown. The UART drain delay applies only to tracing.
With a native client the counters also cover correctness probes.

Final ReleaseSafe run with tracing disabled, three warmups and 30
samples per command. Hyperfine 2.0.0 used direct execution with -N.

| Warm operation | Median ms | p95 ms |
| --- | ---: | ---: |
| Docker 29.10.2 on Wick, Hyperfine | 16.79 | 18.51 |
| Native Wick, Hyperfine | 4.15 | 4.38 |
| Docker on Wick, Python | 17.52 | 17.93 |
| Native Wick, Python | 4.95 | 5.87 |
| Attached API, Python | 2.21 | 2.68 |

Use the same timer for both sides. Python reported about 0.8 ms more
at the median. The attached API phase medians were 1.07 ms for create,
0.059 ms for attach plus wait registration, 0.063 ms for start and
1.03 ms for completion. Investigate creation and launch separately.
The native integration check also exercises a cold pull, quoted arguments,
split streams, late exit after closing both pipes, timeout and recovery.

Use the disposable seed and stage from the matrix instructions above.
Pass an absolute Hyperfine path to enable independent no-shell timing.
Omit the environment variable for Python alone. Raw JSONL and Hyperfine
JSON go under the temporary work directory.

```sh
zig build wick-client -Doptimize=ReleaseSafe
WICK_HYPERFINE="$(command -v hyperfine)" zig build wick-cli \
  -Dwick=true -Dwick-parity=true -Dwick-volumes=true -Dtree=true \
  -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- zig-out/kernel/Image \
  --lifecycle "$work/lifecycle.jsonl" "$work/seed.ext4" zig-out/bin/wick
```

## Live project worker

Use [bounded polling after LOOKUP](PROJECTS.md#worker-scheduling) for
sessions with an authorized project. A separate worker still handles
every host filesystem operation. The policy reduces time spent waiting
for that worker to resume. It retains zero entry and attribute leases,
direct I/O, path confinement and the same number of guest requests.

Run the pair command below twice with fresh CSV paths, once with
`-Dtree-spin=0` and once with the default. Use separate runs with
`-Dtree-handoff=true` for timing diagnostics. These measurements use
the same ReleaseSafe M3 Pro configuration as the prepared image tests.
Milliseconds, median / p95 over 30 samples after three warmups.

| Pair workload | Parked | Lookup polling |
| --- | ---: | ---: |
| Stat 256 mounted files | 28.71 / 32.29 | 25.06 / 25.77 |
| Stat penalty over guest-local | 13.19 / 17.00 | 9.68 / 10.48 |
| Hash 256 mounted files | 47.53 / 52.38 | 34.42 / 35.68 |
| Hash penalty over guest-local | 30.88 / 35.34 | 17.82 / 19.05 |

Subtract guest-local time within each round before calculating the penalty.
Both runs had 114,992 filesystem submissions. VM process CPU for the
entire pair suite including boot and image work was 6.09 versus 6.11 s.
An earlier comparison measured 5.95 versus 6.19 s. These whole-run
samples cannot establish idle cost or CPU overhead for file operations
alone. Polling after every request measured 33.61 ms for mounted hashing.
Keep the narrower policy to avoid polling on unrelated runs of requests.

In separate diagnostic runs, project counts were identical at 17,408
lookups, 35,016 attribute requests, 8,704 opens, 17,664 reads and 402
directory reads. Across the VM, mean GETATTR queue time fell from
3.31 to 0.25 µs. The worker observed another submission during 107,221
of 108,018 polling attempts. These are event observations, not a count
of OS context switches. The worker still signals the vCPU per completion.
The 36,485 GETATTR calls transferred 2,043,160 input bytes and 4,378,200
reply bytes, including FUSE headers. READ replies totaled 466,416,827
bytes across project and staging, including the image eviction tests.

The [developer probe](PROJECTS.md#git-status-and-incremental-c-builds)
also ran with each policy. Twenty rounds, milliseconds, median / p95.

| Mounted workload | Parked | Lookup polling |
| --- | ---: | ---: |
| Clean Git status | 60.22 / 62.02 | 43.14 / 44.42 |
| Dirty Git status | 60.53 / 62.09 | 43.67 / 44.58 |
| Clean status with experimental private index | 38.70 / 40.20 | 29.79 / 31.38 |
| Rebuild one C unit | 18.69 / 19.67 | 18.28 / 19.26 |

Git matched native output and each rebuild matched a clean reference.
The small rebuild difference is inconclusive. The earlier Kiri run
still leads for both mounted operations. Focus next on repeated
metadata requests and preserve same-size edits and atomic replacement.

## Prepared image results

**Keep OverlayFS for sustained sessions.** Reusing the extracted lower tree
removes nearly all warm startup work. The first write to an image file
costs more. Data directories with frequent writes belong on guest-native
volumes. See the separate live project measurements above.

Apple M3 Pro, same ARM64 Alpine digest and CLI as the baseline below,
Linux 6.12.121-wisp with OverlayFS, one vCPU, 256 MiB. ReleaseSafe,
three warmups and 30 measurements per operation. Milliseconds, median / p95.

| Operation | OverlayFS | Fresh tmpfs extraction |
| --- | ---: | ---: |
| Pair API lifecycle | 2.00 / 2.22 | 36.48 / 36.95 |
| Pair API create | 1.11 / 1.23 | 1.09 / 1.16 |
| Pair wait for exit | 0.70 / 0.77 | 35.14 / 35.61 |
| Pair idle API exec | 0.85 / 0.90 | 0.99 / 1.06 |
| Exec during a forced preparation miss | 1.02 / 1.11 | 1.01 / 1.17 |
| Serve CLI run --rm true | 17.85 / 18.69 | 51.09 / 53.52 |
| Serve CLI run with both writes below | 18.36 / 19.63 | 29.84 / 31.54 |
| First one-byte write to 4 MiB file | 0.298 / 0.335 | 0.00088 / 0.00100 |
| Second write to the same file | 0.00104 / 0.00121 | 0.00067 / 0.00075 |

Both modes prepare the same verified host archive once per slot and
manifest. Both verify diff IDs in the guest on extraction. OverlayFS
extracts once per slot and digest, then mounts a fresh writable upper.
The tmpfs control re-reads, rehashes and extracts on every launch. This
measures two complete launch strategies. It does not isolate the cost
of a filesystem mount. The old inline path below lacked guest rehashing.

The write fixture is a separate two-layer offline image. The unprivileged
ARM64 program checks the file begins with zero on every launch. It times
open, a non-truncating one-byte write and close twice using the guest
monotonic clock. No fsync is involved. Only the first write needs a copy
from the lower tree. This does not predict database or large-file throughput.

The original 2 ms probe now arrives after all warm creates and measures
0.85 ms median exec on OverlayFS. To measure real contention, the pair
benchmark also evicts the second slot with the offline image before each
Alpine start. All 30 exec probes overlapped a pending create in both modes.
These are **slot misses with local image blobs**, excluding registry access.
Pulls can still block dispatch. These results predate shared image bases.
The current pair harness keeps Alpine pinned and uses a distinct manifest
digest for the timed miss by appending JSON whitespace to a disposable
copy of its manifest. The layer bytes stay identical. Alternating this
digest with the offline fixture evicts only the idle entry.

The new warm API lifecycle was faster than the earlier 2.60 ms Kiri run.
CLI run still trailed Kiri's 16.06 ms. Pair mounted file hashing remained
46.79 ms versus 16.50 ms locally. Retest on equivalent guest resources
before making broader performance claims.

To compare both modes, use the reproduction commands below and include
`pair-tmpfs` and `serve-tmpfs` in the mode loop. Use a fresh stage and
output filenames. The harness reports host archive size and preparation
time alongside the per-operation CSV. See [base ownership](DETACHED.md#image-base-lifetime).

## Original baseline

2026-12-13, Wick 9d10ff6 plus the Python harness in this change.
Local CSV files record nanoseconds for 30 observations
per measured operation. Empty cells indicate unmeasured combinations.

**Initial findings.**
Wick starts a process in an existing container quickly. Starting a container
from a cached image takes about 20 times as long as on Kiri and blocks
unrelated API work. The file tests show a second cost hidden by fast exec.

### Results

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

### Initial decisions and experiments

1. **Warm launch.** [Create.stage](../src/wick/engine/Create.zig) calls
   [Store.stageMounted](../src/wick/images/image.zig) synchronously from request
   dispatch. Every warm create revalidates cached bytes, inflates layers,
   checks their uncompressed hashes and [writes the launch file](../src/wick/container/launch.zig).
   The [guest](../src/wick/guest/rootfs.zig) also rebuilds a private root. The timings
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

The [Python harness](../src/wick/harness/architecture_bench.py) adapts the pinned
[kiri-bench lifecycle and API workloads](https://github.com/libracoder/kiri-bench/blob/a4e471cfe584f8aaaf5ba0166d7a00c21835a12a/kiri_bench.py#L265-L397).
It uses ARM64 Alpine, three warmups per operation, then 30 samples. The
observed index was `sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc`,
ARM64 manifest `sha256:ca854714302d4ae20c984954864dd1e314230ddbf2164d78300429d975f9c306`.
The harness uses the mutable alpine tag. Verify matching digests on reruns.

- All containers use network none. API lifecycle keeps a sleeping sibling
  and times create, start, wait for zero exit and delete. CLI run is isolated
  because pair only accepted detached starts at the time. Serve accepts one active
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
run. A failed run may leave partial data. Keep raw samples local. The original combined
`agents/architecture-samples.csv` is ignored. Do not pool different modes.

```sh
python3 -B src/wick/harness/architecture_bench.py kiri "$HOME/.kiri/run/docker.sock" "$work/share" "$work/kiri.csv"
python3 -B src/wick/harness/architecture_bench.py colima "$HOME/.colima/$profile/docker.sock" "$work/share" "$work/colima.csv"
```
