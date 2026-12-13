# Wisp and Wick prototype history

Archived experiments, results and proposed follow-ups. See [PLAN.md](PLAN.md) for current priorities.


[NOTES.md](NOTES.md) describes the longer-term architecture. The first end-to-end target is a stock Docker CLI running a preloaded ARM64 container through Wick on one Apple Silicon Mac.

## 0. Establish the build and hardware baseline

Pin an exact Zig build and record the reference macOS and SDK versions. Add a minimal Wisp library, diagnostic executable, and pure test target. Generate a small set of Hypervisor.framework bindings from the selected SDK and check layouts against the headers. Give generation and drift checking explicit build targets as soon as the first generator lands.

**Done when** a clean checkout builds and runs pure tests, and a signed diagnostic creates and destroys a VM on the reference Mac. Record entitlement and runtime capability results, including interrupt controller availability, before choosing the minimum macOS version.

## 1. Execute a minimal ARM64 guest

Implement VM and single-vCPU ownership, RAM mapping and checked guest address translation, and enough exit dispatch to run a reproducible assembly fixture.

**Done when** the fixture reaches a known exit, repeated runs release all resources, and a forced partial startup failure exercises rollback.

Verified on the reference Mac with `zig build hvf-smoke`. The probe checks the HVC syndrome and register marker, rejects an invalid entry after vCPU creation, and runs the fixture again after teardown.

## 2. Boot Linux to Zig PID 1

Pin a kernel revision, configuration, and initramfs build. Implement direct Image loading, boot registers, FDT, early serial, interrupts, timers, and shutdown. Check guest layout in pure tests and validate the FDT with an independent parser.

**Done when** one diagnostic command boots the pinned guest, observes a userspace readiness marker within a timeout, and shuts it down cleanly. Record VM setup and boot-to-ready timings.

Verified on the reference Mac with the Ubuntu ARM64 Image identified in [README.md](README.md). PID 1 returned from a virtual timer sleep, printed its readiness marker, and powered off. One Debug run measured 325 ms from kernel entry to readiness with verbose console output.

## 3. Add storage and guest control

Verified the two-boot smoke path with a temporary file-backed disk and a framed Virtio console. PID 1 answers a correlated host ping on each boot. Pure tests cover malformed queues and shutdown during a partial reply. One persistent worker performs block operations and wakes the vCPU for completion. A shutdown test submits a write, changes the guest buffer, and checks the original bytes and used ring after draining the worker. The initial smoke backend permitted one outstanding operation per disk.

Implement Virtio-MMIO split queues, console, and block support. Cover negotiation, reset, descriptor validation, and completion. Define message versioning, size limits, request correlation, and disconnect behavior for the Zig guest agent. Evaluate virtio-vsock as the durable transport. A framed virtio console can carry the first slice if vsock delays it.

**Done when** the guest retains flushed test data across reboot and answers a host control request. Exercise malformed queues and shutdown during pending I/O.

## 4. Run a container through Wick

The fixture uses a small Linux namespace launcher and a preloaded static ARM64 executable. The socket-pair replay verifies two runs and their separate output streams and exit codes through the v1.52 handlers. Live Docker CLI 29.10.2 validation remains open because the development sandbox denied Unix socket binding. The reference kernel has OverlayFS as a module, and this fixture uses an initramfs root.

Configure Linux for namespaces, cgroups v2, OverlayFS, and seccomp. Evaluate an existing OCI runtime for the first slice. Start Wick with one shared VM and a per-user Unix socket. Pin a Docker CLI and Engine API revision, record the client's negotiation and create, attach, start, wait, and remove requests, and generate applicable API types from the upstream schema. Verify stream framing and lifecycle semantics separately.

**Done when** the stock Docker CLI runs and removes a preloaded fixture with networking disabled, receives its expected stdout, stderr, and exit status, and reuses the VM on a second run. Exercise guest disconnect and document the verified compatibility surface.

## 5. Expand against developer workloads

Use the next runnable workload to prioritize registry pulls, persistent state, networking and port forwarding, multi-vCPU support, host filesystem sharing, ballooning, Compose, and buildx. Evaluate shared-memory IPC and snapshots against measured needs. Record cold boot, warm container start, idle CPU and memory, and relevant I/O results with the host, guest configuration, and workload. Use equivalent configurations for comparisons.

### 5a. Batch guest-local block I/O

Accept up to eight outstanding direct chains in one fixed staging budget. Execute them in order on one worker and publish completions together. This targets guest-local layers and caches.

**Verified** with pure tests for write, flush, read ordering, staging exhaustion, descriptor reuse, reset and shutdown, plus the two-boot Linux disk probe. The probe checks persistence and control. Measuring throughput and tail latency under sustained queue depth remains open.

### 5b. Measure sustained block worker throughput and latency

Run `zig build bench-block -Doptimize=ReleaseSafe`. One host producer repeatedly fills a 32-entry split ring at depth 1 or 8 and waits for the entire burst before refilling. Each case warms up with 1,024 requests and measures 16,384 requests of 4 KiB each. Timing covers available-index publication through worker completion and used-ring publication. Payload, status and used-index checks run outside the timed interval. The benchmark fails on unexpected batch sizes or incorrect data.

Median of three runs on arm64 macOS 27.2.1 with Zig 0.17.0 ReleaseSafe. The sandbox denied the CPU model query. Latencies are for a complete burst. Each column is the median of that metric across runs.

| Operation | Depth | Batch | IOPS | p50 µs | p99 µs |
| --- | ---: | ---: | ---: | ---: | ---: |
| Read | 1 | 1 | 280,789 | 3.00 | 10.42 |
| Read | 8 | 1 | 273,376 | 26.50 | 72.25 |
| Read | 8 | 8 | 1,349,461 | 4.79 | 20.92 |
| Write | 1 | 1 | 287,184 | 3.00 | 11.25 |
| Write | 8 | 1 | 271,752 | 26.83 | 62.00 |
| Write | 8 | 8 | 1,265,838 | 6.67 | 11.88 |

The depth-8 single-request case constrains staging to one request, including the cost of retrying the next chain. These figures characterize the current worker with hot RAM and a no-op vCPU wake callback. They exclude guest execution, VM exits, file backing and durable flushes. Measure those costs separately before drawing conclusions about container workloads.

### 5c. Mount a read-only VirtioFS fixture

Verified two consecutive mount, lookup, open, read, close and unmount cycles in one ARM64 Linux guest. The MMIO device exposes tag `wisp`, a high-priority queue and one request queue. It serves only the immutable in-memory file `hello`. No host paths are accessible. The fixture originally handled requests synchronously. It now exercises the worker introduced in 5d.

Run `zig build linux-smoke -Dfs=true -Dfs-module=/path/to/virtiofs.ko -- /path/to/Image`. Omit the module for a kernel with built-in VirtioFS. Ubuntu 6.8.0-117-generic requires its matching uncompressed ARM64 module (tested SHA-256 `b08fd0a005cbe889d5c5dad82f6100c41e33a4e1638c4af902de29e82361418a`). Guest artifacts stay outside the repo.

The build translates Zig 0.17.0's bundled ARM64 Linux UAPI headers on demand. Independent tests check layout and wire bytes. See [Virtio 1.3 §5.11](https://docs.oasis-open.org/virtio/virtio/v1.3/virtio-v1.3.html), [Linux v6.8 FUSE UAPI](https://github.com/torvalds/linux/blob/v6.8/include/uapi/linux/fuse.h) and [VirtioFS driver](https://github.com/torvalds/linux/blob/v6.8/fs/fuse/virtio_fs.c).

### 5d. Export an explicit read-only host directory

Keep host filesystem work off the vCPU thread. Bound outstanding requests and inode references, enforce directory confinement during concurrent path changes, and drain pending work before releasing handles. Test missing paths, symlink escapes, host edits and atomic replacement. Measure lookup, directory scan and small read latency separately.

**Verified** on Apple Silicon macOS 27.2.1 with the 5c kernel and module. For the smoke workload, use an absolute disposable directory containing a regular file named `hello` with exactly `hello from wisp` followed by LF. The guest can read other files in the export too. No directory is exported by default.

```sh
zig build linux-smoke -Doptimize=ReleaseSafe -Dfs-root=/absolute/path/to/share \
  -Dfs-module=/path/to/virtiofs.ko -- /path/to/Image
```

The root descriptor stays open until worker shutdown. The vCPU snapshots one request at a time and publishes the staged reply. A persistent worker handles filesystem calls and resets. The backend allows 128 nodes including the root and eight simultaneous sequential directory streams. New child paths resolve from the pinned root with macOS `O_RESOLVE_BENEATH` and `O_NOFOLLOW_ANY`. Symlinks are unsupported. Existing file handles and directory streams keep their identity across renames. Direct reads see in-place edits, and fresh lookup distinguishes an atomic replacement. These semantics were tested in `zig build test-export` without a VM. No writable mounts, watcher forwarding or long-lived metadata caching yet.

Guest timings in µs from the second of two mounts, 128 samples per operation, Zig 0.17.0 ReleaseSafe, 1 vCPU, 256 MiB, warm host files, no networking. Each scan includes open, reading through EOF and close. The larger directory adds 255 empty files named `example-1.zig` through `example-255.zig`. Each cell shows p50 / p99 from one run.

| Root files | Path lookup with statx | Full directory scan | 16-byte pread |
| ---: | ---: | ---: | ---: |
| 1 | 69.75 / 83.08 | 85.00 / 116.42 | 17.67 / 26.83 |
| 256 | 72.54 / 94.88 | 224.83 / 290.83 | 17.71 / 30.17 |

### 5e. Measure developer trees and reduce metadata overhead

Run a deterministic nested tree walk with stat and small reads. Track FUSE operations and worker wakeups per file, quantify inode pressure and verify host edit visibility. Compare with equivalent Colima and guest-local workloads before choosing where to batch or cache metadata.

**Measured on Wisp and native macOS. Colima comparison pending.** Zig 0.17.0 builds the same walk for macOS, Linux ARM64 and PID 1. It enumerates eight directories containing twelve small Zig files each, stats every file, opens it, reads and checks its contents, then closes it. One first walk and ten warm walks give 1,056 file visits. The first walk does not flush host caches.

```sh
zig build tree-tools
work=$(mktemp -d /private/tmp/wisp-tree.XXXXXX)
zig-out/bin/tree-host create "$work/tree"
zig-out/bin/tree-host run "$work/tree"
zig build linux-smoke -Doptimize=ReleaseSafe -Dtree=true -Dfs-root="$work/tree" \
  -Dfs-module=/path/to/virtiofs.ko -- /path/to/Image
```

Add `-Dtree-attrs=true` to the build options to trial 1 ms attribute validity in LOOKUP and GETATTR replies. Entry validity stays zero and file reads remain direct. Linux may retain stale metadata during the validity interval and timer granularity affects expiry. This is a benchmark option only. The default remains zero.

Median of three runs on macOS 27.2.1, Wisp ReleaseSafe with the 5c kernel, one vCPU and 256 MiB. Workload binaries use Zig's small optimization mode throughout. Warm time is the median of each run's ten warm samples, then the median across runs. Guest-local storage here is RAM-backed initramfs. The walk is synthetic and has no build or Git step.

| Storage | First walk (ms) | Warm walk (ms) | GETATTRs | Worker signals/file | Peak nodes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Native macOS | 1.28 | 1.13 | — | — | — |
| Guest initramfs (baseline boots) | 0.43 | 0.38 | — | — | — |
| Wisp VirtioFS, zero validity | 19.90 | 19.32 | 4,411 | 11.72 | 3/128 |
| Wisp VirtioFS, 1 ms attributes | 13.89 | 13.26 | 103 | 7.64 | 4/128 |

Signals count submissions to the worker, including mount and teardown. They do not measure scheduler wakeups. The trial reduced warm time by 31%. Both modes still issued 2,200 lookups and 2,200 forgets. Node pressure was low on this workload. No production caching decision follows from these data.

**Live edits** passed for both modes using a fresh disposable tree each time. Add `-Dtree-watch=true` to run the edit probe instead of timings. When the guest prints `tree waiting for edit`, overwrite `pkg0/mod0.zig` in place with `edited` and LF. At `tree waiting for replacement`, atomically rename a new file containing `replacement` and LF over it. The guest polls with a bounded retry count and checks the new size and contents plus the original descriptor's contents. This tests eventual visibility, without establishing watcher support or a maximum visibility delay.

**Open comparison.** Colima 0.10.3 with VZ, VirtioFS, one vCPU and 0.25 GiB failed during Lima startup because the sandbox denied boot-session ID access. Run `tree-linux run /path/to/tree` inside the VM on the same read-only export with the binary outside the tree. Record the guest kernel, mount and cache settings, and memory before comparing. Use `tree-linux watch /path/to/tree` on a separate disposable copy for the edit probe.

### 5f. Return metadata with directory listings

Use the 5e tree command with `-Dtree-attrs=true`. Independently toggle `-Dtree-plus=true` for FUSE READDIRPLUS and `-Dtree-entries=true` for 1 ms positive name validity. Both switches default off and require tree mode. The name trial can keep an old mapping visible briefly after replacement. Keep it separate from attribute validity, which controls inode metadata.

The guest and host must both accept FUSE_DO_READDIRPLUS on INIT. Each complete record contains a 128-byte entry, 24-byte directory header and name padded to an eight-byte boundary. The worker uses the same confined path resolution as LOOKUP. Each positive entry acquires one lookup reference. Dot entries, symlinks and failed lookups return names with zero node IDs. The backend stops adding speculative nodes at 112 of 128 slots, leaving 16 available for ordinary requests. See [Linux v6.8 fuse.h](https://github.com/torvalds/linux/blob/v6.8/include/uapi/linux/fuse.h) and [fuse_direntplus_link](https://github.com/torvalds/linux/blob/v6.8/fs/fuse/readdir.c).

**Results.** Same 96-file workload and guest configuration as 5e, with 1 ms attributes in every case. Three rounds each ran the four cases in table order. Each column reports the median across those three boots. LOOKUP and worker signal counts cover the first walk, ten warm walks and mount lifecycle. First-walk numbers do not imply cold host caches.

| Directory mode | Name validity | First (ms) | Warm (ms) | LOOKUP | Worker signals | Peak nodes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| READDIR | 0 | 13.48 | 12.88 | 2,200 | 8,065 | 4 |
| READDIRPLUS | 0 | 16.56 | 14.57 | 2,200 | 9,245 | 14 |
| READDIR | 1 ms | 10.44 | 8.86 | 1,144 | 4,758 | 105 |
| READDIRPLUS | 1 ms | 6.12 | 5.61 | 59 | 3,667 | 105 |

Each READDIRPLUS run returned 1,144 positive entries in 198 directory requests. With zero name validity, LOOKUP traffic stayed constant and the guest sent additional FORGET requests. With 1 ms name validity, batching reduced warm time by 37% relative to ordinary listings with the same validity. The combined reduction from the attribute-only baseline was 56%. These results cover a small sequential tree. Before enabling caching by default, exercise trees larger than the node budget, concurrent walks, repeated replacements, deletes and stale handle recovery. The external Colima comparison remains open.

### 5g. Scale VirtioFS inode tracking independently of open files

Each export preallocates 1,024 node slots at startup. A generation and slot number identify each node. Path hash buckets narrow the search for repeat lookups, with full relative path and file identity checks for collisions. Only FORGET and RELEASE together can retire a referenced node. The worker drops unused descriptors in round-robin order while retaining lookup references. It pins open files and keeps at most 128 cached descriptors, excluding the root, eight possible directory streams and transient path probes. Reopening uses the confined root and checks device, inode, generation and birth time. A replaced or deleted path returns ESTALE on a failed identity check. If all descriptors are pinned, a new file open returns EMFILE until one is released.

The final 16 node slots are reserved for ordinary lookups. Under pressure, READDIRPLUS can return names without acquiring new lookup references. Ordinary lookups above the cache threshold have zero name validity. A guest retaining all 1,024 references can still exhaust this bounded table.

Run the 5e commands with the same `-Dtree-groups=N` on both `zig build tree-tools` and `zig build linux-smoke`. Generate a fresh directory per size. N ranges from 1 to 128 packages with 12 files each, default 8. To reproduce the scale measurements, enable `-Dtree=true -Dtree-plus=true -Dtree-attrs=true -Dtree-entries=true`. Add `-Dtree-parallel=true` for the separate two-reader stress probe. Both threads walk the same mount eleven times on one vCPU and verify every file. Timing includes thread startup and join.

**Hardware results.** Same Apple Silicon configuration as 5f, ReleaseSafe with experimental READDIRPLUS and 1 ms name and attribute validity. Medians across three boots. Warm time uses ten walks per boot. The first walk does not flush host caches. Descriptor counts cover the cache only. Evictions and signals include the first walk and all ten repeats.

| Files | First (ms) | Warm (ms) | Peak nodes | Peak cached descriptors | Evictions | Signals/file |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 96 | 6.09 | 5.21 | 105 | 104 | 0 | 3.47 |
| 768 | 51.06 | 46.67 | 833 | 128 | 9,387 | 3.45 |
| 1,536 | 187.91 | 168.14 | 1,011 | 128 | 11,425 | 5.15 |

The 96-file result is close to the previous 5.61 ms run. The larger walk exposes the cost of the fallback. Doubling files from 768 to 1,536 increased warm time by 3.6×. The concurrent 1,536-file probe completed 33,792 verified visits and peaked at 1,014 nodes and 128 cached descriptors. Host tests cover stale IDs after reuse, replacement and deletion after descriptor eviction, pinned handles surviving FORGET, and recovery when all cached descriptors are pinned.

### 5h. Compact inode paths and bound metadata pressure

The export now holds up to 4,096 nodes and the same 128 cached file descriptors. The root, transient probes and open directory streams remain separate from the descriptor cache. macOS path resolution still starts at the pinned root. A node owns its complete relative path so it can outlive its parent and reopen after descriptor eviction.

| Per-export storage on ARM64 | 5g | 5h |
| --- | ---: | ---: |
| Node record bytes | 1,104 | 72 |
| Node slots including root | 1,024 | 4,096 |
| Total fixed storage bytes | 1,135,856 | 837,272 |

Fixed storage is the Zig layout size of the export, node array and any separate path storage. It excludes allocator rounding, worker buffers and kernel resources. The build checks that this total stays within 1 MiB. The new path pool has 8,192 reusable 64-byte blocks. Each carries 62 path bytes and a link. A path can use up to 17 blocks for 1,023 bytes. Long names and deep trees can therefore exhaust path storage before reaching the node limit. Speculative lookups leave room for 16 ordinary lookups with maximum-length paths. Under pressure the export stops granting positive name validity, and READDIRPLUS can still return names without acquiring references. Exhausting either budget with live references can still return EMFILE.

The 5g procedure now accepts up to 384 groups. Use matching `-Dtree-groups` values for `tree-tools` and `linux-smoke`. The benchmark reports fixed storage, peak path blocks, inode references and cached descriptor use separately.

**Paired hardware measurements.** The 5g and 5h signed ReleaseSafe probes ran on the same host, kernel and fixture with 5g's experimental READDIRPLUS and 1 ms name and attribute validity. Each size had six pairs of boots, reversing order each pair. Times are medians of the ten-walk warm medians. The 384-group case used three 5h boots only because the 5g tool limited group count to 128.

| Files | 5g warm (ms) | 5h warm (ms) | 5h peak nodes | 5h peak cached descriptors | 5h signals/file |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 96 | 6.10 | 5.78 | 105 | 104 | 3.48 |
| 768 | 50.48 | 50.17 | 833 | 128 | 3.45 |
| 1,536 | 147.96 | 99.43 | 1,665 | 128 | 3.45 |
| 4,608 | — | 409.60 | 4,083 | 128 | 4.22 |

The 1,536-file walk took 33% less time. Its worker submissions fell from 5.13 to 3.45 per file while descriptor evictions rose from 11,425 to 18,979 over eleven walks. The 4,608-file workload still shows higher per-file cost at saturation. This synthetic fixture uses short paths that fit in one block. Long-path tests separately cover fragmentation, parent retirement, descriptor eviction, failed insertion and reset.

**Stress and edit checks.** Two guest threads on the same vCPU verified 101,376 file visits on the 4,608-file tree, peaking at 4,085 nodes and 128 cached descriptors. The first attempt exhausted the original one-million-exit probe budget. Timed tree probes now allow the larger of one million exits and 32 exits per planned visit. The rerun used 1,306,118 of 3,244,032 exits. The 30-second host alarm still applies. The separate live-edit probe passed on the same tree size for both in-place changes and atomic replacement.

### 5i. Measure the cost of repeated opens

The 1,536-file workload evicted more descriptors despite fewer worker signals. Separate the cost of host open, identity verification, reads and close under warm and pressure workloads. Measure before changing replacement policy. Keep the descriptor ceiling, stale-ID checks and edit semantics in the comparison.

**Measured on Apple Silicon.** Add `-Dtree-profile=true` to the serial 5h tree probe. The single worker accumulates call counts and elapsed nanoseconds without allocating or logging per request. The host reports after joining the worker. Timing compiles out by default. The second root OPENDIR starts the warm interval. All nine profiled boots saw eleven root opens and ten warm reads per file. Late releases count when processed. Root setup and reset cleanup are excluded.

Three alternating pairs of signed ReleaseSafe boots per size used the 5h fixture, READDIRPLUS and 1 ms name and attribute validity. The first two columns of times are medians of guest warm medians. Remaining times are medians of worker totals divided by ten, in ms per warm walk.

| Files | Guest off | Guest profiled | Host openat | Of which READDIRPLUS | Verify | pread | Close |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 96 | 5.62 | 5.56 | 1.166 | 0.981 | 0.047 | 0.105 | 0.040 |
| 1,536 | 99.41 | 99.97 | 22.087 | 19.000 | 0.796 | 1.673 | 1.653 |
| 4,608 | 373.00 | 371.89 | 85.617 | 53.332 | 3.065 | 5.170 | 5.971 |

Open includes directory streams and failed attempts. Verify includes fstat, type and identity checks and the path bucket search. GETATTR is timed separately. Close includes discarded probes, eviction, retirement and closedir. These samples include clock overhead and omit other worker and guest work. They do not predict savings from skipping an open.

At 96 files, all 1,093 warm identity matches had a resident descriptor and the candidate was discarded. At 1,536 files, 17,370 matches needed a descriptor and 399 already had one (median counts across ten warm walks). Direct reopens stayed at zero because resolution opens the candidate before checking residency. Peak cached descriptors were 104, 128 and 128. The stale-ID test covered failed and successful reopens. The 4,608-file live-edit probe verified in-place writes and atomic replacement.

### 5j. Reduce speculative opens under pressure

Measure which READDIRPLUS probes fail to produce a usable entry and which lead to another demand lookup. At 4,608 files, demand opens alone took 27.83 ms per warm walk. Test earlier fallback to plain directory entries under metadata pressure against 5i on all three sizes. Track worker signals, opens and guest time together. Preserve confined path resolution, identity checks, the 128-descriptor ceiling and live edits. Keep the current policy unless paired runs show a repeatable improvement.

**Implemented.** Under node or path pressure, check the full cached path before opening a READDIRPLUS candidate. An unrelated path in the same hash bucket used to trigger an open even though no new reference could be granted. Return the name with a zero node ID in that case. A matching path still requires a confined open and identity verification. The filter defaults on for the existing `-Dtree-plus=true` trial. Use `-Dtree-filter=false` for the old behavior. READDIRPLUS itself remains opt-in.

**Apple Silicon measurements.** Six pairs per size alternated the signed ReleaseSafe 5i and filtered probes with profiling off, using the same trees and 1 ms validity settings. Guest times are medians of ten-walk warm medians. Signals cover all eleven walks. Open counts come from two additional profiled pairs per size and cover ten warm walks. Each cell shows baseline → filtered.

| Files | Guest ms | Worker signals | READDIRPLUS opens | Demand opens |
| ---: | ---: | ---: | ---: | ---: |
| 96 | 5.625 → 5.626 | 3,669 → 3,668 | 1,040 → 1,040 | 53.5 → 53 |
| 1,536 | 100.70 → 100.57 | 58,272.5 → 58,267 | 16,640 → 16,640 | 1,135.5 → 1,129.5 |
| 4,608 | 372.40 → 363.35 | 213,714.5 → 213,650 | 44,480 → 40,790 | 20,554.5 → 20,549 |

The pressure case improved 2.4% by median and won five of six pairs. The losing pair took 405.21 ms filtered versus 367.20 ms baseline. Smaller trees never reached metadata pressure. Directory opens were unchanged at 90, 1,290 and 3,850 respectively. Direct reopens stayed at zero. All runs respected the 128-descriptor limit. The filtered live-edit run verified in-place writes and atomic replacement on the largest fixture.

With `-Dtree-profile=true`, a bounded table of 64-bit path fingerprints counts the first demand lookup after each probe within a walk. These approximate diagnostics never govern file access. Both pressure pairs recorded zero table drops. Each baseline had 5,440 skipped candidates and 3,690 opens without a grant. Every one saw subsequent demand. Filtering skipped all 9,130 before open and preserved all 40,790 grants. About 2,900 grants still saw demand. Counts exclude repeat demand for the same probe, so they do not sum to total demand opens.

### 5k. Explain repeated demand lookups

Measure the timing of first and repeat demand lookups relative to directory grants, validity expiry and FORGET. Separate directory and file traffic. Determine how much of the pressure workload comes from zero-validity demand entries versus expired grants. Keep the existing validity windows and live-edit checks while establishing the baseline.

**Measured on Apple Silicon.** The serial `-Dtree-profile=true` probe now groups successful demand lookups by file type and the previous reply for that path in the same walk. It measures elapsed host time from reply preparation to the next resolution and records when FORGET drops the last lookup reference for that node ID. Expiry is relative to the advertised entry window as seen by the worker. Guest receipt and kernel cache decisions are unobserved. The bounded fingerprint table resets at each root open.

Three signed ReleaseSafe boots per size used the 5j filter, READDIRPLUS and unchanged 1 ms name and attribute windows. Counts sum 30 warm walks per size. Every demand open was accounted for, with zero table drops or lookup errors.

| Files | First demand without a grant, file / dir | After expired grant, file / dir | Repeat after zero-validity demand, file / dir | Total |
| ---: | ---: | ---: | ---: | ---: |
| 96 | 0 / 0 | 0 / 158 | 0 / 0 | 158 |
| 1,536 | 0 / 0 | 0 / 3,383 | 0 / 0 | 3,383 |
| 4,608 | 25,560 / 1,830 | 10 / 8,717 | 25,560 / 0 | 61,677 |

At pressure, 41.4% of demand opens followed a zero-validity file reply and 14.1% followed an expired grant. The remaining 44.4% had no grant in that walk. Repeat file demand arrived after 33.84 µs on average. In 25,496 of 25,560 repeats the last reference had already been forgotten, on average 11.36 µs before the retry. Expired directory grants averaged 3.34, 9.86 and 10.58 ms old in ascending tree size. No expired grant had a recorded final FORGET before demand. The separate 4,608-file live-edit probe passed for in-place changes and atomic replacement.

### 5l. Test bounded reuse of pressure lookups

Trial a short nonzero entry window for demand-resolved regular files while metadata is under pressure. Measure actual guest reuse, live inode and path peaks, demand failures and FORGET timing. Compare paired guest times and worker signals against 5k across all three sizes. Keep the existing reserve, descriptor ceiling, confinement and stale-ID checks. Exercise concurrent walks and live replacement before considering a default change.

**Decision.** Keep the 5k default. The opt-in `-Dtree-reuse=true` trial requires `-Dtree-entries=true`. It grants at most 100 µs to demand-resolved regular files at 4,081 through 4,084 live nodes. Above that range, or under path pressure, validity remains zero. Speculative admission still stops at 4,080, leaving the same 16 slots for demand. The live count controls eligibility, not how long Linux retains references.

Four alternating pairs of signed ReleaseSafe boots per size compared the same 5k fixture and settings with profiling off. Times are medians of guest warm medians. Signals span all eleven walks. Each cell shows baseline → trial.

| Files | Guest ms | Worker signals | Peak nodes | Peak path blocks |
| ---: | ---: | ---: | ---: | ---: |
| 96 | 5.56 → 5.51 | 3,666.5 → 3,666 | 105 → 105 | 104 → 104 |
| 1,536 | 97.72 → 96.76 | 58,265.5 → 58,261 | 1,665 → 1,665 | 1,664 → 1,664 |
| 4,608 | 365.81 → 524.39 | 213,611 → 289,919 | 4,083 → 4,087 | 4,082 → 4,086 |

Only the largest tree reached the trial window. It was 43% slower by median and lost every pair. Three profiled pressure boots recorded 37,204 short replies in 30 warm walks. Of these, 37,202 reached a successful OPEN without another lookup and two saw repeat demand. No final FORGET was observed for a short reply before the path sample was replaced or the walk ended. This does not measure its eventual lifetime.

The extra live nodes kept the export above the threshold for normal name validity. All 122,487 warm READDIRPLUS grants saw demand. For 112,947 zero-validity file grants, the final FORGET preceded demand by 470 µs on average. Total demand opens rose from 61,677 in 5k to 175,052, with zero warm lookup errors or dropped samples. The separate two-thread run verified 101,376 visits with peaks of 4,089 nodes, 4,088 path blocks and 128 cached descriptors. The live-edit probe passed for both in-place writes and atomic replacement.

### 5m. Separate refresh validity from admission pressure

Test preserving normal name validity on verified refreshes of already tracked paths while still denying new speculative allocations at the reserve. Keep short demand reuse off for the control and measure its interaction separately. Check whether retained references exhaust transient capacity under changing trees, concurrent walks and live replacement. Compare paired guest time, worker signals, demand opens and failures against 5k before changing defaults.

**Decision.** Keep the 5k default. The opt-in `-Dtree-refresh=true` trial requires `-Dtree-entries=true`. A node admitted with normal validity before pressure can refresh that window while Linux still holds a lookup reference. The host still opens the confined path and verifies identity. A replacement starts a new generation. Neither a speculative miss nor a transient demand allocation gains admission through this rule. Node size stayed at 72 bytes.

Four matched sets of signed ReleaseSafe boots varied the order of the three configurations on the 4,608-file tree. Times are medians of ten-walk VirtioFS warm medians. Signals and demand LOOKUP requests are median whole-boot counts across eleven walks. Profiling was disabled for timing.

| Configuration | Warm ms | Worker signals | Demand lookups | Peak nodes | Peak path blocks |
| --- | ---: | ---: | ---: | ---: | ---: |
| 5k | 376.66 | 213,773 | 22,628 | 4,083 | 4,082 |
| Refresh | 372.70 | 213,706 | 22,632.5 | 4,083 | 4,082 |
| Refresh and 100 µs reuse | 377.63 | 213,750.5 | 22,586.5 | 4,087 | 4,086 |

Refresh alone won four pairs by 0.82–6.13 ms. The median difference was about 1%, with essentially unchanged demand and worker traffic. The combined trial avoided the 5l regression but offered no clear advantage over 5k. Separate profiled boots recorded 20,612, 20,576 and 20,527 warm demand opens respectively, with zero demand errors. Only 40 combined-trial warm replies used the short window. All led to OPEN without another lookup. Of 40,830 directory grants, 2,957 saw demand.

**Pressure checks.** Each configuration completed a walk series while three batches atomically replaced one file per directory on a disposable copy (1,152 replacements with identical contents). The two-thread trials each verified 101,376 visits. Refresh peaked at 4,086 nodes, combined at 4,090, both below 4,096 and at the 128-descriptor ceiling. The combined live-edit probe verified changed contents in place and after replacement. A host test held an old generation across 32 replacements under path pressure and checked block recovery after each final FORGET. These runs did not exhaust transient capacity.

### 5n. Measure VirtioFS worker handoff cost

The pressure workload still submits about 4.2 worker signals per file. Separate queue wait, backend service and completion delivery for the most frequent operations. Use bounded opt-in timing and compare uninstrumented guest times across the three tree sizes. Check concurrency and shutdown with pending requests before changing scheduling. Keep host filesystem work off the vCPU.

**Implemented and measured.** The vCPU stages one request and signals the existing event. The worker optionally polls that event for a bounded number of iterations after waking the vCPU, then parks as before. A zero limit parks immediately. No new threads, I/O on the vCPU, per-request allocations, buffer copies or locks. The upper bound is 4,095 acquire loads and spin hints per completion. Reset and shutdown use the same event. The worker joins before the probe reads the totals.

`-Dtree-handoff=true` records four awake-clock samples per request in fixed storage. Queue time runs from staged submission to worker start. Service covers device processing including the backend. Delivery runs from processing completion through reply copy and used-ring publication. It excludes interrupt handling and guest consumption. Spin hits count observed event signals, which may include control notifications. Timing is off by default.

**Reproduce** with Zig 0.17.0, Python 3, the same ARM64 kernel and module, and a separate matching tree-host fixture for each group count (8, 128, 384). The benchmark uses one signed binary per size. It reports two traced boots followed by four pairs in alternating order without trace clocks, as JSON lines. Each trace must account for every submission.

```sh
zig build tree-bench -Doptimize=ReleaseSafe -Dtree=true -Dtree-groups=384 \
  -Dfs-root="$TREE" -Dfs-module="$MODULE" -Dtree-attrs=true \
  -Dtree-entries=true -Dtree-plus=true -Dtree-spin=2048 -- "$IMAGE"
```

**Apple Silicon results.** The 5k cache policy, one vCPU and one worker were held fixed. Each cell shows parked → 2,048 polls. Guest time is the median of warm medians. CPU is the median child process user plus system time across a complete boot, including guest-local work. Traced queue means include the first traversal and are separate from guest timing.

| Files | Warm ms | Process CPU ms | Mean queue µs | Median VM exits |
| ---: | ---: | ---: | ---: | ---: |
| 96 | 5.78 → 4.33 | 425 → 437 | 3.95 → 0.25 | 47,032 → 49,128 |
| 1,536 | 98.26 → 67.12 | 1,638 → 1,667 | 5.60 → 0.31 | 252,203 → 266,695 |
| 4,608 | 366.55 → 245.22 | 5,043 → 5,178 | 5.26 → 0.15 | 842,640 → 867,679 |

Mean worker timings in µs per request on the 4,608-file tree follow. Each mode has one diagnostic boot. Scheduling and clock overhead affect these samples.

| Operation | Queue | Service | Delivery |
| --- | ---: | ---: | ---: |
| LOOKUP | 5.82 → 0.10 | 14.84 → 10.45 | 3.60 → 6.67 |
| OPEN | 5.13 → 0.27 | 0.10 → 0.03 | 1.69 → 1.23 |
| READ | 4.39 → 0.11 | 1.13 → 0.74 | 2.79 → 1.04 |
| RELEASE | 6.17 → 0.10 | 0.09 → 0.03 | 3.93 → 1.04 |
| FORGET | 4.95 → 0.11 | 0.93 → 0.44 | 2.60 → 0.75 |
| READDIRPLUS | 5.22 → 0.12 | 65.40 → 59.50 | 2.49 → 3.85 |
| All | 5.26 → 0.15 | 5.12 → 4.19 | 2.87 → 1.89 |

Polling won all 12 pairs and reduced warm time by 25–33%. Process CPU rose 1.7–2.7% and VM exits increased at every size. Keep polling opt-in pending intermittent-workload and energy measurements. A two-thread polling run verified 101,376 visits and the live-edit run verified both writes and replacement. Tests cover pending reset, shutdown, restart, truncated headers and requests with payloads.

### 5o. Run a live host source tree inside a Wick container

Deliver a complete read-only bind-mount workflow from an explicit macOS export through Wisp and the guest mount namespace to a Wick-launched ARM64 workload. Keep the export generic in Wisp. Wick selects the allowed source and validates the Docker request and destination. Use the pinned API and existing fixture image. Reject unsupported writes, paths outside the export and conflicting mounts. Verify isolation across repeated containers, cleanup on startup failure and disconnect, and host edits and atomic saves during a run. Exercise API replay and the stock CLI where available. Report container startup and warm tree timings separately from VM boot and compare parked and bounded polling under sustained and intermittent work. Keep compatibility claims scoped to tested workflows.

**Implemented and verified through Docker Engine API v1.52 replay.** Wick accepts one read-only bind of the exact configured absolute export to `/src` in the preloaded ARM64 fixture. It accepts the literal `SOURCE:/src:ro` form or a structured bind with `ReadOnly=true`. The client cannot choose another host path, writable mode, additional mount or arbitrary destination. Wisp opens the export once. Only the mount decision and run ID cross the control channel. The probe still serves two foreground containers per VM with networking disabled.

The child makes mount propagation private, mounts VirtioFS read-only with nodev, nosuid and noexec, changes root, drops to UID/GID 65534 and executes the fixture. Mount lifetime follows the child namespace. The mounted run checks write denial and reads the generated package tree. The second run checks that `/src` is empty. Both streams and exit code 7 were verified. This is a fixed workload, not a general OCI image or arbitrary host directory runner.

**Recovery and edits.** The separate `-Dwick-fail-start=true` replay forced exec failure after mounting, verified empty streams and exit 36, then completed the isolated run and VM teardown. The `-Dtree-watch=true` replay observed an in-place edit and atomic replacement in a disposable tree while retaining the original open handle. Socket-pair tests cover disconnected attach and wait clients and a rejected create followed by a valid bind. A live Docker 29.10.2 attempt stopped before connection because the sandbox denied binding the per-user Unix socket (errno 1). Stock CLI compatibility remains unverified.

**Reproduce** with a disposable 128-package tree created by the matching tree-host tool. Set `-Dwick-intermittent=true` for 50 ms pauses between traversals. Use `linux-smoke` instead of `tree-bench` for a single replay.

```sh
zig build tree-bench -Doptimize=ReleaseSafe -Dwick-replay=true \
  -Dtree=true -Dtree-groups=128 -Dfs-root="$TREE" -Dfs-module="$MODULE" \
  -Dtree-attrs=true -Dtree-entries=true -Dtree-plus=true -Dtree-spin=2048 -- "$IMAGE"
```

**Apple Silicon, 1,536 files.** Four alternating pairs per workload with tracing off, using the same signed probe per pair. Medians follow. PID 1 time starts at kernel entry. Container startup runs from just before clone through observation of the fixture's ready line after mount and exec, excluding API negotiation. Warm time excludes the deliberate pauses. CPU covers the complete child process including VM startup and both containers.

| Workload | Polls | Kernel to PID 1 ms | Container startup µs | Warm walk ms | Process CPU ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Continuous | 0 | 329.5 | 536 | 94.12 | 1,475 |
| Continuous | 2,048 | 322.5 | 498 | 68.64 | 1,593 |
| Spaced | 0 | 317.5 | 532 | 102.00 | 1,529 |
| Spaced | 2,048 | 318.0 | 512 | 66.79 | 1,563 |

Polling improved warm time by 27% and 35% respectively. Process CPU increased by 8% and 2%. Keep polling opt-in. These timings do not measure battery use or compare against Kiri or Colima.

### 5p. Persist guest-native build output across Wick containers

Run Virtio block, control and VirtioFS together. Give the preloaded workload a read-only source tree and an explicitly selected writable guest-native cache backed by a disposable disk. Wick owns cache identity and mount policy. Prove reuse by a second container and after a clean VM restart, isolation from an unrelated container and absence of host source writes. Exercise invalid requests, failed startup, full storage and shutdown with pending I/O. Measure cold population, warm reuse, invalidation after an atomic source edit and flush costs separately. Keep disk ownership and teardown explicit and never format an existing user disk.

**Implemented for the Docker v1.52 replay.** Wick accepts the named volume `wick-build` at `/cache` together with the explicitly selected read-only `/src` bind. The shared control format carries a fixed operation and run ID. The guest agent owns the ext4 mount and bind-mounts only the cache subdirectory into authorized child namespaces. The fixture runs as UID 65534. An unrelated fixture checks that both mount points are empty on each boot.

Wisp reads an explicit 16 MiB empty ext4 seed directly into a new, unlinked disk mapping. Both workers drain before their buffers and the VM are released. The guest unmounts ext4 before poweroff, and the host requires a successful Virtio flush. The second VM remaps the same temporary file without reloading the seed. Closing the final descriptor discards the cache. This verifies a clean VM restart within one probe process. Crash recovery, persistence across host launches and live Docker volume management remain open.

**Workload.** The fixture parses the generated u32 constant in `pkg0/mod0.zig` and builds a 256 KiB multiplication table. A BLAKE3 source key selects reuse and a separate digest checks the output. The fixture preallocates the staging file, writes and syncs it, renames it into place and syncs the directory. The full-disk trial reserves space until ENOSPC, requires another publication to fail and verifies the previous artifact. These are synthetic artifact timings, not compiler timings.

**Reproduce** with an empty 16 MiB ext4 image, a guest kernel with ext4 and Virtio block support, and its VirtioFS module. For example, on a machine with e2fsprogs use a fresh temporary directory and a new filename.

```sh
seed_dir=$(mktemp -d) || exit 1
SEED="$seed_dir/empty.ext4"
mke2fs -t ext4 -b 4096 -E lazy_itable_init=0,lazy_journal_init=0 "$SEED" 4096
zig build cache-bench -Doptimize=ReleaseSafe -Dwick-replay=true \
  -Dwick-cache="$SEED" -Dtree=true -Dtree-watch=true -Dtree-attrs=true \
  -Dtree-plus=true -Dtree-entries=true -Dfs-module="$MODULE" -- "$IMAGE"
```

The benchmark creates a disposable source, verifies its contents and modification times around one atomic replacement, and checks the seed digest after each replay. To exercise failed startup use `linux-smoke` with the same seed and a disposable tree root, replacing `-Dtree-watch=true` with `-Dfs-root="$TREE" -Dwick-fail-start=true`.

**Apple Silicon measurements.** Five ReleaseSafe replays each used two boots, seven containers, one vCPU and parked workers. Median guest operation times exclude VM startup, container launch and the wait for the edit. Flush time includes file sync, rename and directory sync within the total.

| Operation | Total ms | Flush ms |
| --- | ---: | ---: |
| Cold build | 1.207 | 0.632 |
| Second container hit | 0.405 | — |
| First hit after VM restart | 0.648 | — |
| Rebuild after atomic replacement | 1.677 | 0.677 |
| Fill, reject publication and verify prior output | 1.568 | — |

All five replays passed. A separate replay failed exec after both mounts, recovered in the next container and verified reuse after restart. An undersized seed failed before boot. Pure tests cover mount authorization, invalid control frames, malformed source, corrupted output and shutdown with staged block and filesystem requests. The original two-boot block, bare Wick and source-only replays still pass.

### 5q. Give a Wick workload a working network path

Deliver a complete bounded Virtio-net path from a Linux guest to a disposable host-local service. Pin and verify the ABI, separate generic packet transport from Wick network policy, and compare macOS backend options against entitlement and distribution constraints. Start with explicit local endpoints. Exercise a real request and response in a container, keep network-disabled containers isolated, and verify concurrent traffic alongside source reads and cache writes. Test malformed chains, backpressure, disconnect, reset and teardown with pending I/O. Report throughput, latency, CPU, copies and wakeups with an equivalent guest-local baseline. Keep external connectivity and Docker port publishing claims limited to verified workflows.

Implemented in the signed replay. Wisp translates the pinned Zig 0.17.0 Linux Virtio headers and exposes a modern MAC-only device with separate split RX and TX rings. The vCPU owns the rings. A synchronous backend exchanges one borrowed Ethernet frame in place. One fixed buffer holds a reply across RX starvation. Subsequent packets drop until RX resumes. Disconnect and reset discard any held reply. Tests exercise these transitions, cyclic descriptors, short and mixed-direction chains, unsupported offloads and malformed packets.

Wick opts the first build container into `wick-local`. It uses the probe VM's eth0 and exchanges IPv4 UDP datagrams with a disposable ARP and echo peer at 10.73.0.1 port 19001 inside the macOS process. Disabled containers get private network namespaces. The unrelated fixture checks that eth0 is absent and the peer is unreachable. This verifies one connected container per VM, with no TCP, DNS, external route, published port or live Docker client.

The in-process peer needs no host socket or extra networking entitlement. An ordinary unprivileged socket broker could reach selected services with explicit endpoint policy and asynchronous I/O. Apple's vmnet offers host, shared and bridged modes (macOS 27.2 SDK, vmnet/vmnet.h). Unprivileged use depends on [Apple's restricted networking entitlement](https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.vm.networking). Keep that distribution dependency optional.

Reproduce with the 5p empty seed and an ARM64 kernel with built-in Virtio-net.

```sh
zig build net-bench -Doptimize=ReleaseSafe -Dwick-replay=true -Dwick-net=true \
  -Dwick-cache="$SEED" -Dtree=true -Dtree-groups=8 -Dtree-attrs=true \
  -Dtree-plus=true -Dtree-entries=true -Dfs-module="$MODULE" -- "$IMAGE"
```

Six alternating pairs on Apple Silicon with Linux 6.8.0-117, two boots per replay. Each boot checks 1,024 sequential 1 KiB echoes including sender and sequence while reading source and using the ext4 cache. All 24 boots observed overlap. The loopback control runs the responder inline in the guest with the same signed binary. Medians below use per-boot means including initial address resolution. Throughput counts request payload once. Process CPU covers the connected container from command to exit including concurrent storage.

| Path | Cache | RTT µs | MiB/s | Process CPU ms | Replies during cache work |
| --- | --- | ---: | ---: | ---: | ---: |
| Virtio-net | Cold | 12.06 | 81.0 | 13.85 | 221 |
| Loopback | Cold | 9.78 | 99.8 | 11.61 | 225.5 |
| Virtio-net | Restart | 11.65 | 83.8 | 13.26 | 53 |
| Loopback | Restart | 9.42 | 103.6 | 11.06 | 63.5 |

Median device totals per connected boot were 2,207,954 bytes copied (one gather and one scatter per exchange), 1,058 queue kicks and 1,026 interrupt assertions. The control recorded zero for all three. Neither uses a host network worker, so there are zero network worker wakeups. Interrupt assertions do not measure scheduler wakeups. Only unsolicited IPv6 frames dropped. These are sequential echo costs, not saturation measurements.

### 5r. Reach an explicit host TCP service from a Wick build

Connect a build container to a disposable loopback HTTP server through an opt-in unprivileged backend. Compare a guest socket proxy and a userspace TCP implementation for compatibility, CPU, copies and distribution cost before choosing the transport. Keep endpoint authorization in Wick. Bound connections, bytes and timeouts. Keep blocking work off the vCPU and define worker ownership, cancellation and reset before adding concurrency. Verify partial reads and writes, slow peers, refusal, half-close, denied destinations, disabled containers and teardown under load. Transfer and verify an artifact during source reads and cache writes across two boots. Compare small requests and bulk transfers against guest loopback and recheck UDP and storage performance.

**Status — implemented, host TCP verification pending.** The signed probe with `host-tcp` failed at the macOS loopback bind under the execution sandbox. No automatic fallback. The separate `host-pair` diagnostic uses a macOS Unix stream socket pair. Only the guest loopback control exercised TCP here.

| Design considered | Compatibility | CPU and copies | Distribution |
| --- | --- | --- | --- |
| Fixed Wick service proxy | Requires a cooperating guest client and explicit endpoint policy | Kernel TCP handles retransmission. Staging and one request per chunk cost copies and VM exits. | Uses existing Zig and system sockets |
| Userspace TCP behind Virtio-net | Could support unmodified Linux TCP clients | Adds stream state, timers, checksums and reassembly on the host. Could avoid per-chunk pulls. | Requires implementing or shipping and maintaining a stack |

Selected the proxy for a bounded experiment. The comparison above is architectural. We have no userspace TCP measurements. The only host destination is a disposable listener on 127.0.0.1 with a kernel-assigned port. The host preconnects and checks the accepted peer before VM startup. One thread drives both ends of that stream. The guest sends exact GET requests and ordered chunk pulls over the 5q UDP path. It cannot choose a host address, port or arbitrary request. Only the authorized build can use the broker. A 16-slot ring bounds read-ahead to 16 KiB. The worker owns stream I/O, never touches guest RAM and publishes immutable chunks until consumed. Reset after a request cancels the service. Teardown wakes and joins the worker before closing sockets. Stream readiness waits are limited to 500 ms. The guest limits busy retries and checks every byte and sequence number.

Use the 5q `net-bench` command with `host-tcp` after `"$IMAGE"` to compare macOS loopback with guest TCP. Substitute `host-pair` to reproduce the diagnostic. Both commands alternate six pairs of two-boot replays. Each runs two HTTP/1.1 requests on a preconnected stream. Small request timing includes first guest address resolution on the proxy path. Bulk timing includes the second request, the 1 MiB response and half-close. The CPU column covers the first container including storage, excluding host connection setup.

| Verified path | Cache | 1 KiB µs | 1 MiB throughput MiB/s | Process CPU ms |
| --- | --- | ---: | ---: | ---: |
| Host socket pair via Virtio-net | Cold | 78.0 | 73.5 | 17.23 |
| Guest TCP loopback | Cold | 31.0 | 113.4 | 10.98 |
| Host socket pair via Virtio-net | Restart | 75.5 | 72.6 | 17.72 |
| Guest TCP loopback | Restart | 31.1 | 116.2 | 10.58 |

All 24 boots observed transfer progress during cache work. Disabling Nagle on the responder reduced a guest debug bulk transfer from 54 ms to 9 ms. The cold proxy median still involved 1,061 kicks and 2,214,422 bytes of device copies. Separate UDP replays measured 12.18 µs cold and 11.79 µs after restart. Five cache replays passed with medians of 1.297 ms cold, 0.412 ms warm, 0.656 ms after restart and 2.028 ms after replacement. The replacement result was slower than 5p. Repeat interleaved trials before attributing a regression.

### 5s. Batch host artifact delivery and verify the TCP path

Close the 5r macOS loopback verification gap on a host permitting local listeners. Keep the socket pair as an independent diagnostic. Compare the current pull protocol with bounded windowed delivery over Virtio-net. Preserve authorization, guest isolation and reset semantics. Include delayed consumers, lost or repeated requests, short RX buffers and interrupted builds. Quantify copies, kicks, CPU, small-request latency and bulk throughput against 5r under identical storage load. Check cache replacement and UDP performance in alternating runs. Keep the simpler path if batching fails to improve measured costs.

**Implemented with an outstanding host TCP check.** The signed `window-tcp` probe still failed at `LoopbackBind` under the sandbox. All host service results below use the explicit socket-pair diagnostic. No claims about host TCP throughput or external connectivity.

Wick's `WIN` control operation keeps the 5r small GET separate. Bulk requests identify the first chunk in an eight-chunk window. Asking for the next window acknowledges the previous one. The 16 KiB worker ring holds the unacknowledged window and one window of read-ahead. Retries replay retained data including the final window. Guest verification tracks distinct sequence numbers and checks every byte. Wisp limits each request to eight same-size replies, including across RX starvation. The device reuses the frame header and never retains guest slices. A short RX buffer loses one frame. Reset clears the pending frame and cancels active work.

The first interleaved cache trial exhausted 256 busy retries. After eight immediate retries the guest now waits 500 µs between attempts. Six subsequent alternating pairs completed both boots, source replacement, cache reuse and the full-volume check. Median replacement times were 1.674 ms for single pulls and 1.811 ms for windows, including 0.716 and 0.808 ms of flush time respectively. Replacement runs in a later container after transfer, so these samples cannot establish a causal storage regression.

Reproduce using the 5q `net-bench` command with `window-pair` after `"$IMAGE"`. The runner alternates single pulls, windows and UDP in forward and reverse order. Change the step to `cache-bench` and add `-Dtree-watch=true` for the replacement comparison. Substitute `window-tcp` on a host allowing local listeners. For fault injection use `linux-smoke` with the 5q options, an explicit `-Dfs-root` containing the 5p source fixture and `window-loss` after the image. Both boots recovered from a deliberately lost bulk request and a missing interior reply. Pure tests cover interrupted transfers, duplicate and skipped requests, delayed consumers, short RX buffers and reset.

Final ReleaseSafe run on Apple Silicon with Linux 6.8.0-117, six samples per cell, medians across 36 boots. Every boot recorded progress during cache work. CPU includes concurrent storage for the connected container. Bytes count Virtio-net gather and scatter only.

| Path | Cache | 1 KiB µs | 1 MiB throughput MiB/s | CPU ms | Kicks | Bytes copied |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Single | Cold | 104.27 | 69.61 | 19.91 | 1063 | 2218734 |
| Window | Cold | 103.52 | 124.16 | 13.96 | 166.5 | 1262548 |
| Single | Restart | 110.44 | 68.47 | 20.55 | 1063 | 2218734 |
| Window | Restart | 96.44 | 118.69 | 13.76 | 171.5 | 1270143 |

Keep windowed delivery for bulk trials and retain single pulls for comparison. Cold throughput improved 78% with 30% less process CPU. Interleaved UDP averaged 13.13 µs cold and 12.94 µs on restart by median run, slower than the separate 5r run. Recheck UDP and cache timings against the previous revision on the same host before attributing differences to the device.

### 5t. Reclaim idle guest memory across Wick workloads

Implement a bounded Virtio balloon with pinned ABI checks, host-controlled targets and explicit ownership of guest pages. Verify safe reclamation across guest and host page sizes, partial inflation, duplicate or invalid page numbers, deflation, reset and shutdown. Demonstrate physical memory returned to macOS between real builds and restored on demand. Measure idle footprint, reclaim latency, warm startup and storage and network throughput with and without ballooning. Preserve the cache and verify workload outputs across repeated cycles. Keep the outstanding loopback check independent of balloon support.

**Implemented as an opt-in single-vCPU trial.** Wisp exposes a traditional Virtio 1.3 §5.5 balloon with two split queues and a host target in 4 KiB units. The pinned Zig Linux headers supply the ABI. One 16 KiB table tracks all 65,536 guest page frames in this 256 MiB VM. The device validates bounded lists, rolls back malformed chains and waits for both the guest's actual count and the owned page count to match. Only complete groups of four can lose backing. Reset drops ownership. Deflated memory already has anonymous backing and faults in on demand.

The signed probe waits for the sole vCPU to exit and storage workers to drain. It checks active rings and borrowed chains before replacing backing. Each complete run is unmapped from HVF, replaced in its original host address range and remapped before reentry. Failure aborts the boot. An earlier whole-VM unmap increased warm startup from 0.55 to 1.17 ms. Keeping unrelated mappings intact avoided most of that penalty.

Run with the same empty 16 MiB seed, module and ARM64 Linux image as 5q. The reference kernel has Virtio balloon built in.

```sh
zig build net-bench -Doptimize=ReleaseSafe -Dwick-replay=true -Dwick-net=true \
  -Dballoon=true -Dwick-cache="$SEED" -Dtree=true -Dtree-groups=8 \
  -Dtree-attrs=true -Dtree-plus=true -Dtree-entries=true \
  -Dfs-module="$MODULE" -- "$IMAGE" balloon
```

Six alternating pairs, two boots per replay. The same signed binary runs with a zero or 64 MiB target. Before each of the first two containers, the agent touches and releases 96 MiB of anonymous memory, signals idle, then verifies zero-filled pages while touching another 96 MiB after resume. The second cycle occurs between builds. The host uses macOS `mincore` to count resident pages of the guest RAM mapping at idle and after reuse. These are immediate snapshots. Process footprint and sustained idle behavior remain unmeasured. Warm startup runs from guest clone preparation to the fixture's ready line, excluding the synthetic memory exercise. Cache throughput divides the 262,208-byte artifact by the complete warm hit time including source read and digest verification. Network throughput measures the first container's 1 MiB windowed transfer over the host socket-pair diagnostic.

Medians on the reference Apple Silicon host with Linux 6.8.0-117. All 24 boots completed both cycles and verified the cache and network output.

| Boot and target | Idle MiB | Restored MiB | Reclaim ms | Deflate ms | Touch ms | Warm start ms | Cache MiB/s | Network MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| First, zero | 179.23 | 179.23 | — | — | 21.91 | 0.589 | 530.8 | 128.7 |
| First, 64 MiB | 115.33 | 179.28 | 2.63 | 1.27 | 28.22 | 0.598 | 518.1 | 129.3 |
| Restart, zero | 179.22 | 179.22 | — | — | 23.47 | 0.599 | 539.3 | 132.7 |
| Restart, 64 MiB | 115.24 | 179.20 | 2.63 | 1.30 | 29.50 | 0.561 | 539.8 | 133.3 |

The first cycle reclaimed about 56 MiB of resident RAM. The between-build cycle reclaimed about 64 MiB. Reusing the synthetic working set cost an additional 6.0–6.3 ms after deflation. Keep this opt-in until longer idle intervals and realistic working sets justify an automatic policy. A separate two-boot replay without the balloon also passed.

### 5u. Run Linux through an embeddable Wisp VM lifecycle

Move single-vCPU RAM, HVF, GIC, register setup and shutdown ownership out of the signed Linux probe into a small allocator-aware Wisp API. Keep Wick control, memory policy and benchmark decisions outside the library. Exercise the same runtime from a minimal Linux boot and the combined source, cache, network and balloon replay. Verify rollback after partial startup, shutdown during pending work, repeated boots and device reset. Compare boot latency, idle CPU, resident memory and the 5t workload against the current probe before accepting the extraction.

**Implemented.** A Zig consumer imports `wisp` and calls `Vm.init(allocator, images)` with an uncompressed ARM64 kernel, matching DTB and initramfs. The runtime copies the images into sparse RAM and owns the host mappings, GIC, vCPU and optional block and filesystem workers. This first API uses the 256 MiB single-vCPU board in `guest/platform.dts`. The caller supplies a compatible DTB, signs its executable for Hypervisor.framework and keeps all lifecycle calls on the creating thread.

Construct devices over `vm.ram` at `Vm.ram_base`, then call `vm.start(io, devices)` once. The caller keeps attached devices and their backing alive through `stop`. Use a bounded loop over `vm.next()`. On an MMIO exit route the access and call `vm.complete(value)` once, passing zero for a store. On progress check host work and on power-off leave the loop. The embedder owns its external timeout. `stop` drains workers before destroying their vCPU wake target. `deinit` also stops an active VM and releases the RAM and allocator-backed state. A failed HVF destroy leaves RAM reserved. Wick, UART logging, device routing, balloon policy and trial limits stay in the caller.

The signed recovery check deliberately attaches a filesystem with the wrong RAM base after block worker startup. A second VM resets one outstanding sector write and stops with another pending. Both use the original staged bytes. The same process then boots Linux. A separate temporary Zig package depending only on Wisp also booted Linux to PID 1 and handled power-off. The following command combines recovery and idle measurement.

```sh
zig build linux-smoke -Dvm-recovery=true -Didle-sample=true -- "$IMAGE"
```

ReleaseSafe medians from six alternating pairs on the reference Apple Silicon host with Linux 6.8.0-117. Saved binaries from 1680153 with the same idle instrumentation and the extracted runtime ran 12 minimal boots and 24 combined boots. Idle CPU uses process CPU time divided by elapsed time over a 250 ms guest sleep after readiness. RAM counts resident guest mapping pages. Combined trials used the 5t 64 MiB target, disposable cache and socket-pair backend.

| Metric | Prior probe | Wisp VM |
| --- | ---: | ---: |
| Kernel entry to PID 1, ms | 319 | 317 |
| Idle CPU, % of one core | 0.103 | 0.099 |
| Minimal resident RAM, MiB | 81.36 | 81.35 |
| Between-build idle RAM, MiB | 115.23 | 115.29 |
| Warm container startup, ms | 0.568 | 0.562 |
| Warm cache, MiB/s | 529.6 | 550.9 |
| Cold 1 KiB request, µs | 77.25 | 83.50 |
| Cold bulk, MiB/s | 133.0 | 129.9 |
| Restart bulk, MiB/s | 133.9 | 133.3 |

Keep the extraction. The cold request was 6.25 µs slower and cold bulk throughput fell 2.3%. The restart request measured 77.13 µs versus 78.29 µs previously. Track both phases as the device path changes. These samples establish a local baseline only.

### 5v. Run a persistent Wick guest with interruptible host control

Use the embeddable lifecycle to keep one VM warm across independently arriving client requests. Move blocking client I/O off the vCPU, bound pending work and define cancellation and ownership for each request. Let an embedding thread request shutdown while Linux is idle or a device is busy. Test disconnect, backpressure, failed exec, device reset and clean restart with preserved cache contents. Exercise repeated source, storage and network workloads and compare idle CPU, resident RAM, warm startup and shutdown latency against 5u. Keep an in-process replay for restricted hosts and report live Docker client results separately.

**Implemented.** Wick owns a single blocking HTTP worker. It borrows a fixed batch of at most two fixture stream lines and one exit line, then publishes one command. The VM owner alone handles guest memory, network authorization, balloon transitions and console interrupts. The fixture buffers stdout and stderr until exit. A second exchange while one is pending fails with `ControlBusy`. Accepted sockets use nonblocking sends. Attach or wait disconnects release their handles. A control reset after HELLO aborts the session and rejects stale replies.

After `start`, embedding threads can call `Vm.interrupt` to wake the owner or `Vm.requestStop` to make the next owner step return `ShutdownRequested`. Finish any outstanding MMIO access. Cancel socket waits by closing the cancellation peer and join the Wick worker and every external caller before `vm.stop()`. The VM drains storage before destroying the vCPU. This forced stop does not guarantee a clean guest filesystem. Normal Wick shutdown sends STOP and waits for Linux to unmount and power off.

The persistent probe admits eight sequential runs under the existing 120 s alarm and 15 s client poll timeout. The first create of each run arrives over a socket pair from a separate thread after 25 ms. The remaining fixture requests use the regular replay. Live probes accept `-Dwick=true -- "$IMAGE" persistent` with the same run bound. The sandbox denied Unix listener binding with errno 1, so live Docker CLI behavior remains unverified.

Use the disposable 5t source tree and read-only ext4 seed for the combined replay.

```sh
zig build linux-smoke -Doptimize=ReleaseSafe -Dwick-replay=true \
  -Dtree-groups=8 -Dfs-root="$TREE" -Dfs-module="$MODULE" -Dtree=true \
  -Dtree-attrs=true -Dtree-plus=true -Dtree-entries=true \
  -Dwick-cache="$SEED" -Dwick-net=true -Dballoon=true -- "$IMAGE" persistent
zig build linux-smoke -Dvm-recovery=true -Didle-sample=true -- "$IMAGE"
```

Hardware checks verified 16 stream and exit pairs over two boots, 3,072 UDP replies per boot, cache reuse across restart, full-volume recovery and an isolated final run. Replacing the network and balloon flags with `-Dwick-fail-start=true` and dropping the trailing mode verified exit 36 followed by successful runs. The recovery probe requested stop from another thread with a staged sector write and again during the 250 ms Linux sleep. The idle owner returned in 44 µs in one debug sample, then the same process booted and powered off normally.

Six alternating ReleaseSafe pairs against ba7103f used the same minimal idle probe and the 5t `window-pair` replay. Minimal CPU excludes Wick. RAM counts resident guest pages. Shutdown measures host observation of the Linux power-down line through the VM release log, including pipe scheduling. Warm startup measures guest fixture startup within each boot.

| Median | 5u | 5v |
| --- | ---: | ---: |
| Minimal idle CPU, % of one core | 0.073 | 0.069 |
| Minimal idle RAM, MiB | 81.34 | 81.34 |
| Between-build RAM, MiB | 115.31 | 115.30 |
| Warm startup, first boot, ms | 0.547 | 0.577 |
| Warm startup, restart, ms | 0.574 | 0.527 |
| Shutdown, first boot, ms | 2.973 | 2.887 |
| Shutdown, restart, ms | 2.987 | 3.011 |
| First boot bulk, MiB/s | 131.65 | 129.47 |
| Restart bulk, MiB/s | 133.62 | 133.42 |

First-boot warm startup rose 30 µs and bulk throughput fell 1.7%. Restart startup improved by 47 µs. These local samples show no consistent latency win. Keep the worker for interruptibility and measure end-to-end client latency as the fixture grows.

### 5w. Run overlapping Wick jobs with independent cancellation

Replace single-digit fixture correlation with a versioned bounded protocol for concurrent jobs. Keep the serial replay as a baseline. Supervise two isolated guest processes, stream output before exit, cancel one job while the other finishes and reclaim its mounts and descriptors. Bound buffering for slow readers and reject excess creates predictably. Verify shutdown with both slots occupied, interrupted starts, repeated slot reuse, cache isolation and recovery after device reset. Compare client-visible startup, throughput, idle CPU and resident RAM against 5v on the same single-vCPU board before adding CPUs.

**Implemented for the in-process replay.** The serial v1 path remains the default. Pass `overlap` to the cache replay to switch from the initial HELLO to Wick v2. The guest and host share the codec in `wick/protocol.zig`. Each command grants one event, with a 32-byte line limit, eight hex digits for a monotonically increasing job ID and zero reserved for session messages. The guest limits a session to 256 commands. A full table returns busy without replacing either child. An ID remains retired after exit or rejection.

PID 1 owns two namespace-isolated children and four close-on-exec pipe readers. Each stream retains up to 192 bytes while assembling the fixture lines. The guest polls both jobs, forwards bounded output before waiting for exit and reaps the exact PID before reusing a slot. Each job has its own read-only source mount. Only the build sees the writable cache. The guest rejects a second writer to protect the staging file. The host worker owns two sets of Docker create, attach, wait and start socket pairs. Accepted sockets use `O_NONBLOCK` so a stalled attach reader loses only that stream. The VM owner still handles all console descriptors and interrupts.

```sh
zig build linux-smoke -Dwick-replay=true -Dvm-recovery=true \
  -Dtree-groups=8 -Dfs-root="$TREE" -Dfs-module="$MODULE" -Dtree=true \
  -Dtree-attrs=true -Dtree-plus=true -Dtree-entries=true \
  -Dwick-cache="$SEED" -- "$IMAGE" overlap
```

**Hardware verification.** The recovery probe reset the console with both slots occupied, joined the worker and discarded that boot's scratch disk. Two subsequent boots shared a fresh disposable disk. On each boot four pairs delivered the holding child's stdout to its attach socket before cancellation, rejected a third start, returned 137 to the cancelled waiter and verified the builder's streams, exit 7 and cold or reused cache. Each boot also cancelled a child immediately after clone and reaped two occupied slots at shutdown. Both shutdown waiters received 137 before the host acknowledged drain. Serial network and balloon replay still passed 16 runs across two boots. The separate failed-exec replay verified exit 36 followed by successful runs.

**Measurements.** Six alternating ReleaseSafe pairs used the same ARM64 kernel, single vCPU, disposable source and ext4 seed. Add `-Didle-sample=true -Doptimize=ReleaseSafe` and omit recovery for timing. The 5v comparison used 9b0f487 with host timestamps and an attach socket peek added to its serial cache replay. Measured from the start of create through the first fixture bytes visible on attach and through verified wait completion for the second build in each boot. Idle covers the 250 ms sleep after readiness. RAM counts resident guest pages.

| Median | 5v first boot | 5w first boot | 5v restart | 5w restart |
| --- | ---: | ---: | ---: | ---: |
| Idle CPU, % of one core | 0.124 | 0.109 | 0.127 | 0.121 |
| Idle RAM, MiB | 83.21 | 83.20 | 83.27 | 83.26 |
| Warm first output, ms | 1.523 | 1.204 | 1.650 | 1.165 |
| Warm completion, ms | 1.541 | 1.396 | 1.682 | 1.303 |
| Warm builds/s including companion lifecycle | 649 | 427 | 595 | 480 |

The rate is the median reciprocal of one warm trial's duration. Serial trials run one build alone. Overlap trials include creating the companion, rejecting the excess start, cancelling and verifying both exits. The extra lifecycle work reduced effective build throughput. V2 also filters the fixture timing prelude locally while v1 logs it through the kernel console. The earlier first output cannot be attributed solely to scheduling. These figures describe a local fixture. Live Docker concurrency, arbitrary byte streams and sustained throughput remain unverified.

### 5x. Decouple Wick control from bulk output

Move the two-job replay beyond single-line fixture streams. Use a bounded binary transport with explicit per-job flow control. Keep cancellation and shutdown responsive when either reader stalls. Compare a batched console path with the smallest viable alternative on the same single-vCPU board before choosing a permanent transport. Exercise interleaved stdout and stderr, embedded zeros, partial reads, disconnects, generation reuse and reset under load. Measure sustained delivered bytes/s, time to first byte, cancellation latency, host CPU, resident RAM and exits per MiB. Retain the 5w replay for regression checks.

**Implemented for the two-job fixture.** Wick v3 negotiates binary output after the original HELLO. The shared path uses hvc0 for commands and batched output. The separate experiment routes only payloads through hvc1, reusing the inactive NIC slot at SPI 37. Both keep the single-vCPU board and the same host worker. The line-based v1 and v2 replays remain available.

Each grant names a 32-bit generation and permits one 16 KiB batch containing alternating 4 KiB stdout and stderr records. The 16-byte little-endian header carries the version, event kind, generation, sequence or status, and payload length. The console owner copies bounded fragments before completing guest descriptors. The worker borrows one completed batch, frames Docker attach output and retains a short write in the corresponding job's window. It grants more credit only after the previous window drains. A reset revokes the binary sink and aborts the session before another VM can reuse the slot.

**Hardware checks.** In the first round a short nonblocking send saturated the first reader's socket. The second job delivered 128 KiB before the host cancelled the blocked job and continued to 8 MiB. The second round reused both slots with new IDs, swapped the slow reader and disconnected it before cancellation. The final pair saturated both sockets before shutdown. Each boot verified 16 MiB at the receiving endpoints, including embedded zeros, partial reads crossing record boundaries, both successful exits and all four cancelled waiters. Separate recovery runs reset the active output device under load, discarded the scratch disk and completed two fresh boots. The 5w overlap regression also passed recovery and both normal boots.

Run six alternating ReleaseSafe pairs with a disposable source and the read-only 5t seed.

```sh
zig build bulk-bench -Doptimize=ReleaseSafe -Dwick-replay=true \
  -Dtree-groups=8 -Dfs-module="$MODULE" -Dtree=true -Dtree-attrs=true \
  -Dtree-plus=true -Dtree-entries=true -Dwick-cache="$SEED" -- "$IMAGE"
```

For reset checks use `linux-smoke` with the same options, add `-Dvm-recovery=true -Dfs-root="$TREE"` and append `shared`, `separate` or `overlap` after the image.

| Median across 12 boots per path | Shared | Separate |
| --- | ---: | ---: |
| Verified delivery, MiB/s | 170.84 | 181.41 |
| Time to first client read, ms | 1.270 | 1.288 |
| Slower cancellation, µs | 74.06 | 74.19 |
| Both blocked jobs stopped, µs | 126.83 | 117.79 |
| Host process CPU, ms | 103.30 | 100.85 |
| Resident guest RAM, MiB | 84.62 | 85.68 |
| VM loop exits per verified MiB | 1,998.31 | 1,998.38 |

Throughput includes client setup, verification, cancellations and stopping the last pair. CPU includes the in-process readers. First read starts at the first create. Cancellation and shutdown end after wait verification, before VM teardown. RAM samples guest mapping residency at completion. Exit counts use the owner loop from first command to final acknowledgement.

**Decision.** Keep the shared console as the baseline. A dedicated console gained 6.2% throughput while consuming the NIC slot and about 1 MiB more RAM. It left the roughly 2,000 exits per MiB unchanged. Keep both benchmark modes. The fixed producer writes complete alternating records and the replay schedules one grant at a time. These results do not establish arbitrary process streaming or live Docker performance.

### 5y. Reduce VM exits for bulk guest communication

Attribute the 5x exits by device, register and direction. Compare a coalesced console path with a bounded shared-memory data ring on the same board. Keep control and cancellation independent of reader progress, preserve the NIC slot and limit memory pinned by each job. Validate guest indices, generation rollover, short final writes, abandoned grants, cancellation during transfer and reset with outstanding buffers. Measure delivery rate, p95 cancellation, CPU, resident RAM and exits per MiB against 5x. Keep the simpler transport if the alternative cannot demonstrate a repeatable gain without compromising isolation.

**Implemented for the signed replay.** The owner profiles accesses by device, MMIO address and direction from the first command through the final reply. The benchmark reconciles these counters with non-MMIO progress returns and rejects an overflowed profile. In a representative 5x replay, 30,906 of 31,974 loop exits came from the console, evenly split across queue notifications (writes to 0x050), interrupt status (reads from 0x060) and acknowledgements (writes to 0x064). VirtioFS accounted for 18 accesses. The remaining 1,050 were progress returns.

Two new modes use the same 256 MiB single-vCPU board. Both leave SPI 37 available to the NIC.

- `coalesced` groups four 16 KiB payloads under a single 64 KiB console credit. This reduces worker wakeups but Linux still fragments large tty writes.
- `ring` transfers the same four payloads through a rotating per-job ring. Only a 16-byte publication notice crosses the console. The ring-specific device tree reserves 144 KiB within guest RAM, with 64 KiB per job and 16 KiB for metadata and alignment. A separate 137-byte final write per completed producer exercises the short path. Throughput counts the same 16 MiB in all modes and excludes these extra bytes.

PID 1 maps just the reserved region through guest `/dev/mem`, closes the descriptor and applies `MADV_DONTFORK` before cloning. This is an opt-in probe for a trusted fixture kernel. The ordinary DTB has no ring reservation. The grant specifies the job generation, expected sequence, number of slots and exact lengths. A guest memory barrier precedes the notification. While the single vCPU is stopped, the owner computes offsets from the grant, checks the guest metadata and copies each bounded slot to host storage. Only after complete validation does the worker get the snapshot. No client or worker owns guest pages. Adding another vCPU would require revisiting this synchronization contract.

**Verification.** Tests cover invalid indices, lengths, sequence limits, wrapping indices, retired generations, short tails and abandoned grants. Hardware runs cancel a partially delivered stream while its peer progresses, disconnect a reader, then stop with both sockets saturated. Ring recovery abandons a live four-slot grant while the other reader is stalled. The probe discards that disk before two normal boots. The coalesced and original overlap replays also exercise recovery.

Use the 5x `bulk-bench` command to run all four modes, rotating and reversing order across six rounds. For hardware recovery use the 5x `linux-smoke` instructions with `ring` or `coalesced`. Each mode contributes 12 boots and 24 cancellation timings. Cancellation p95 uses the nearest rank from request to verified wait completion. This omits any delay before the replay decides to cancel. CPU includes the in-process clients. Resident memory measures guest pages at completion.

| ReleaseSafe, final run | 5x shared | 5x separate | Coalesced | Ring |
| --- | ---: | ---: | ---: | ---: |
| Verified delivery, MiB/s | 179.79 | 177.62 | 230.26 | 573.08 |
| Owner loop exits/MiB | 1,998.31 | 1,998.38 | 1,662.28 | 121.19 |
| Host process CPU, ms | 98.04 | 98.67 | 75.06 | 38.18 |
| Resident guest RAM, MiB | 84.59 | 85.70 | 84.62 | 84.84 |
| First client read, ms | 1.287 | 1.300 | 1.418 | 1.295 |
| Cancellation p95, µs | 100.96 | 90.08 | 94.46 | 98.54 |
| Stop both jobs, µs | 109.88 | 108.92 | 111.60 | 118.90 |

All rows except cancellation are medians. The first matched run measured 192.92 MiB/s shared and 617.76 MiB/s ring. The final matched run again showed roughly 3.2× throughput, 94% fewer exits and 61% less host CPU time. Cancellation tails varied. In an additional run that overlapped compilation and tests, ring cancellation p95 reached 215.71 µs versus 80.92 µs shared. The samples establish a repeatable bulk gain on this host. They do not establish a latency advantage under load.

**Decision.** Keep the ring for controlled high-volume output and retain the shared console for compatibility. The dedicated console has no clear advantage here. Keep selection explicit until the agent can negotiate a safe mapping and fall back on unsupported guests. This is a synthetic output fixture with one active grant at a time. Live Docker streaming and concurrent NIC traffic were outside the measurement.

### 5z. Negotiate a restricted bulk transport and run mixed workloads

Replace the guest physical memory device dependency with a mapping restricted to the Wick region. Negotiate capabilities at startup, retain console fallback and fail closed on inconsistent layout or version. Keep filesystem, block and network devices active while a job streams and another is cancelled. Test reader stalls, early disconnect, reset, guest restart and cancellation arriving during a grant. Compare throughput, cache progress, network latency, CPU, idle RAM and p95/p99 cancellation under sustained load against 5y. Include request arrival through verified completion in the latency measurement.

**Implemented.** The ring replay negotiates the restricted [UIO mapping](NOTES.md) before opening clients. Supply matching Linux guest modules `uio.ko` and `uio_pdrv_genirq.ko` together. Omitting both on the modular 6.8.0-117-generic guest exercised console fallback on both boots. The signed recovery run reset control during a four-slot grant with a stalled reader, discarded the interrupted disk and completed two fresh boots. Pure tests cover resource bounds, version, layout, capability and cancellation boundaries.

```sh
zig build bulk-bench -Doptimize=ReleaseSafe -Dwick-replay=true \
  -Dwick-net=true -Didle-sample=true -Dbulk-rounds=26 \
  -Duio-module="$UIO" -Duio-platform="$UIO_PLATFORM" \
  -Dfs-module="$MODULE" -Dtree=true -Dtree-groups=8 \
  -Dtree-attrs=true -Dtree-plus=true -Dtree-entries=true \
  -Dwick-cache="$SEED" -- "$IMAGE"
```

For reset testing use `linux-smoke`, replace `-Dbulk-rounds=26` with `-Dfs-root="$TREE" -Dvm-recovery=true` and append `ring` after the image. Use the 5x disposable inputs. The separate console occupies the NIC slot and is excluded from mixed runs.

**Measurement.** One vCPU, 256 MiB, 26 rounds, 52 boots per mode. Each boot verifies 16 MiB across two streams, a stalled reader, early disconnect and shutdown under backpressure. The producers reopen source through virtiofs every 512 KiB, verify the ext4 cache and durably publish eight times per boot. All 2,048 UDP echoes per boot completed during production. The harness checks cache hits across restart and activity on all three devices.

| ReleaseSafe mixed | Shared | Coalesced | Ring |
| --- | ---: | ---: | ---: |
| Verified MiB/s | 114.20 | 130.50 | 223.35 |
| Owner exits/MiB | 2488.97 | 2153.59 | 602.59 |
| Host CPU ms | 152.65 | 130.70 | 86.18 |
| Idle resident guest MiB | 83.40 | 83.39 | 83.41 |
| Final resident guest MiB | 85.23 | 85.23 | 85.58 |
| Cache checks/s | 228.41 | 261.00 | 446.70 |
| Total cache work ms | 35.75 | 36.36 | 38.52 |
| Mean UDP round trip µs | 17.61 | 19.87 | 23.48 |
| Cancellation p95 µs | 677.54 | 1666.00 | 1795.38 |
| Cancellation p99 µs | 1537.58 | 2051.83 | 1994.79 |

Medians across boots except cancellation, which uses nearest ranks over 104 requests per mode. The replay injects a targeted cancellation at the first MMIO exit during the peer's grant reaching 1 MiB. Timing includes waiting for that grant, dispatch, exit 137 and client wait verification. This models arrival inside the VMM and excludes external API ingress. Idle samples precede module loading during a 250 ms PID 1 sleep. CPU includes verification. Cache rate uses the whole replay interval. UDP time includes guest scheduling.

**Decision.** Keep the ring opt-in. In a six-round isolated replay without network or cache traffic, shared reached 143.38 MiB/s and ring reached 306.04 MiB/s, down from 179.79 and 573.08 in 5y. Ring exits stayed close at 122.19/MiB, while host CPU rose from 38.18 to 70.35 ms. Idle RAM was 83.37 MiB. Isolated ring cancellation p95/p99 was 665/721 µs over 24 samples at the 128 KiB boundary. The historical 98.54 µs p95 started later and 5y lacked idle, network and cache samples. These runs cannot isolate the cost of UIO. Mixed ring delivery nearly doubled shared throughput, but UDP took 33% longer and cancellation tails increased.

### 6a. Bound control latency while recovering isolated throughput

Separate mapping, copy and scheduling costs with matched isolated and mixed runs. Measure grant wait, dispatch and verified completion individually. Compare bounded grant sizes and priority for pending control work. Preserve mapping isolation, backpressure and reset safety. Require repeatable gains across runs and report CPU, throughput, UDP latency, cache progress and cancellation tails before changing defaults.

**Implemented.** Use the 5z command with `-Dbulk-policy=all -Dbulk-rounds=6` in place of the previous round count. Repeat without `-Dwick-net=true` for isolated output. Use `-Dbulk-policy=adaptive -Dbulk-rounds=26` for a longer two-way comparison. The policy suites require a negotiated ring. The default port comparison still permits console fallback.

All modes use the same signed guest, slot geometry and verification. The baseline transfers four slots (64 KiB). `ring16` always grants one. `priority` retains the final framed 16 KiB in the existing host window while the cancellation is dispatched and verified. It drains that window before issuing new credit. `adaptive` combines priority with single-slot grants while the peer has undrained output. It resumes four-slot grants after the peer retires. `large_reads` changes only the synthetic client's receive limit, preserving byte verification. Run the 5z recovery command with `adaptive` as the final argument to interrupt a narrow grant.

**Attribution.** The guest times UIO discovery, validation and mapping and reports once after the timed exchange. This interval is inside the host offer round trip. Snapshot time totals descriptor validation and copying on the owner thread. It excludes Linux pipe reads into UIO, socket framing and client verification. Cancellation starts at the same injected arrival as 5z. Grant wait ends after the reply snapshot, dispatch ends when the owner takes the kill command from the worker, and verification ends after guest exit and client wait checks. The benchmark rejects samples whose three phases do not sum to total latency. Each mode reaches the same byte boundary, with arrival earlier in the stream for wider grants. The replay models one in-flight grant. Real API arrivals may have a different distribution.

**ReleaseSafe on Apple Silicon.** Six matched rounds per workload, 12 boots and 24 cancellations per policy. Columns show median delivery and host CPU per boot. UDP is median mean echo time. The two mixed cancellation columns use nearest ranks, so p99 here is the largest observation.

| Policy | Isolated MiB/s | CPU ms | Mixed MiB/s | CPU ms | Checks/s | UDP µs | p95 µs | p99 µs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Ring | 510.8 | 42.0 | 212.2 | 88.2 | 424.4 | 22.7 | 1569 | 1574 |
| Ring 16 KiB | 290.5 | 69.1 | 186.3 | 101.5 | 372.6 | 23.7 | 541 | 1499 |
| Priority | 508.4 | 42.5 | 224.3 | 85.0 | 448.5 | 23.4 | 1822 | 2118 |
| Large reads | 550.4 | 39.2 | 224.6 | 84.8 | 449.2 | 23.1 | 1440 | 1614 |
| Adaptive | 540.7 | 40.1 | 214.1 | 89.3 | 428.3 | 23.7 | 567 | 665 |

The isolated baseline spent 140 µs setting up UIO and 434 µs on host snapshots per 16 MiB. Together these account for under 2% of the median replay interval. The 306 MiB/s result from 5z did not reproduce. The current baseline recovered much of the gap to 5y's 573 MiB/s without changing the mapping. The data leaves the earlier slowdown unexplained. Fixed small grants add substantial CPU cost, and moving just the last client drain behind cancellation leaves the wide grant wait intact.

**Longer mixed comparison.** 26 rounds, 52 boots and 104 cancellations per policy. Adaptive reduced p95 by 39% and p99 by 29% at a 6% throughput cost. The slowest six adaptive samples split evenly between grant wait and verification as the largest component. Dispatch stayed below 14 µs in all six.

| Metric | Ring | Adaptive |
| --- | ---: | ---: |
| MiB/s | 229.8 | 216.1 |
| Host CPU ms | 83.5 | 88.5 |
| Cache checks/s | 459.6 | 432.1 |
| Mean UDP µs | 24.5 | 24.4 |
| Median grant wait µs | 363.0 | 17.0 |
| Median dispatch µs | 52.0 | 8.8 |
| Median verification µs | 271.7 | 91.1 |
| Cancellation p95 µs | 1795 | 1087 |
| Cancellation p99 µs | 2373 | 1680 |

**Decision.** Keep adaptive scheduling opt-in. Cancellation improved in both mixed comparisons. The throughput and CPU gains from the shorter isolated run need independent confirmation. Small grants bound bytes in flight. They cannot bound time spent waiting for a producer.

### 6b. Service control requests during a blocked output grant

Allow PID 1 to handle cancellation while waiting on a producer. Exercise partial stdout and stderr records, a producer that pauses mid-grant, peer disconnect, cancellation of either generation and reset before publication. Bound pending data and work per wakeup, retain snapshot ownership and reject stale completions. Vary request arrival across each grant and report worst-case stalls alongside 6a's matched isolated and mixed metrics.

**Implemented in the Wick v3 replay.** Use the 5z benchmark command with `-Dbulk-policy=interrupt -Dbulk-rounds=8` replacing the old round count. Repeat without `-Dwick-net=true` for isolated output. Use the 5z recovery command with `interrupt` or `blocked` as the final argument. Each reset interrupts a kill before the grant is published. The next two boots exercise both job slots, verify 16 MiB, and stop under backpressure.

- `adaptive` uses the 6a arrival at the first MMIO exit of a narrow grant.
- `interrupt` requests a checkpoint in a 64 KiB peer grant. After 137 bytes of the first stdout record or 137 bytes of the last stderr record (61,577 bytes total), the owner injects cancellation of the stalled peer. The second trial disconnects that peer. The surviving job resumes the same generation and sequence, including any unread record suffix.
- `blocked` starts the victim with a full two-second sleep after writing 137 stdout bytes or one stdout record and 137 stderr bytes. PID 1 must process control while the pipe lacks the rest of the record. Both cases cancel the producer itself and discard its incomplete grant. The other job gets its first credit after verified exit.

For the two checkpoint policies latency starts at receipt of the progress header. Grant wait measures only the handoff at that point and can round to zero. The recorded times exclude reaching the checkpoint. The workloads have different arrival positions and the blocked case changes the victim's work. Treat these as responsiveness tests. The sample maxima give no deadline guarantee.

**ReleaseSafe measurements.** Eight matched rounds per workload, 16 boots and 32 cancellation samples per row. Throughput, CPU, cache rate and mean UDP echo time are boot medians. Nearest-rank p99 is the sample maximum at this size.

| Workload | Mode | MiB/s | CPU ms | Checks/s | UDP µs | Cancel p95 µs | Max µs |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Isolated | Adaptive | 475.0 | 44.2 | — | — | 198 | 205 |
| Isolated | Interrupt | 467.5 | 44.3 | — | — | 331 | 423 |
| Isolated | Blocked | 470.0 | 44.0 | — | — | 338 | 432 |
| Mixed | Adaptive | 206.2 | 92.9 | 412.5 | 23.0 | 653 | 1169 |
| Mixed | Interrupt | 211.4 | 90.9 | 422.9 | 23.9 | 1584 | 1887 |
| Mixed | Blocked | 212.8 | 90.0 | 425.6 | 22.8 | 1114 | 1381 |

**Decision.** Keep checkpoints opt-in. The mixed sleeping-producer maxima were 1,381 µs on stdout and 1,114 µs on stderr. The peer case reached 1,887 µs early and 1,436 µs late. Its median dispatch took 16 µs and verification took 571 µs. The checkpoint permits progress with a partial record but adds a console exchange, and the mixed cancellation tail exceeded adaptive scheduling. Keep the existing defaults.

### 6c. Deliver independent cancellation across the full grant lifetime

Move request arrival off fixture progress notifications. Exercise cancellation before the first byte, during an arbitrary partial read, and racing publication. Keep one bounded pending control request with generation checks, explicit completion ordering and reset teardown. Verify both surviving and cancelled producers with a stalled peer. Compare arrival-to-wait latency and throughput with 6b, including the cost when no request arrives.

**Implemented.** Use the 5z command with `-Dbulk-policy=independent -Dbulk-rounds=4` replacing its round count. Repeat without `-Dwick-net=true` for isolated delivery. Run the 5z recovery command with `live` and `silent` instead of `ring` to reset with an independent kill outstanding. The replay uses the same UIO validation, console fallback and Docker stream verification as 6b.

- `ring` and `polling` compare ordinary grants with polling both descriptors on every record. Both hold the two replay kills until publication, so no independent command interrupts the read loop.
- `interrupt` and `blocked` retain the 6b guest checkpoints for comparison.
- `live` issues a kill alongside the selected peer grant, then races a second kill against the console TX notification before reading the reply. The harness requires 0 bytes consumed in the first case and a full 65,536-byte publication in the second. It verifies the resumed stream and the retained snapshot, including a reader disconnect.
- `silent` saturates the surviving client's socket first. A host thread sleeps 10 ms, timestamps arrival and wakes the vCPU without waiting for guest output. The victim sleeps for two seconds, either without writing or after one stdout record and 137 bytes of stderr. The harness checks offsets 0 and 4,233. The survivor drains its buffered data after verified exit. The owner joins the timer on consumption or teardown.

**Ordering.** The grant stays with PID 1 until preemption or validated publication. The guest checks control before each read with a 500 ms grant deadline and a bounded resume wait. A preempted victim cannot publish. For publication first, only header bytes may follow the snapshot, even if the console combines or fragments replies. Tests cover duplicate requests, wrong generations, impossible byte counts, oversized payloads, snapshot isolation and reset during a timer wait. The replay injects requests within the VMM. External API ingress remains outside the measurement.

**ReleaseSafe results.** Four rotated rounds per workload, eight boots and 16 cancellations per mode. Each row reports median verified throughput, host process CPU and maximum arrival-to-verified-wait latency. With 16 samples, nearest-rank p95 and p99 both equal the maximum.

| Mode | Isolated MiB/s | CPU ms | Max µs | Mixed MiB/s | CPU ms | Max µs | Checks/s | UDP µs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Ring | 530.6 | 40.9 | 604 | 218.9 | 87.8 | 1449 | 437.7 | 24.4 |
| Polling | 525.1 | 41.1 | 561 | 216.7 | 88.5 | 1425 | 433.5 | 24.2 |
| Interrupt | 545.8 | 39.7 | 253 | 218.1 | 87.8 | 1537 | 436.1 | 23.5 |
| Live | 514.2 | 41.7 | 306 | 213.9 | 89.9 | 550 | 427.8 | 24.2 |
| Blocked | 507.2 | 42.1 | 721 | 214.4 | 89.1 | 1472 | 428.7 | 23.3 |
| Silent | 257.3 | 50.4 | 586 | 191.7 | 89.2 | 315 | 383.4 | 13.3 |

**Decision.** Keep independent cancellation opt-in. Polling cost about 1% of throughput in these runs. The largest mixed live samples were 529 µs before output and 550 µs racing publication. The silent case took up to 315 µs without output and 215 µs after partial stderr. The silent throughput interval includes two deliberate 10 ms sleeps, while cancellation timing begins at timer expiry. Those sleeps also change UDP overlap. Checkpoint and independent requests arrive at different positions, and the isolated live maximum exceeded the checkpoint maximum. Repeat with actual clients before drawing latency conclusions.

### 6d. Drive cancellation from independent Wick clients

Connect the bounded live grant path to the per-user Wick socket. Accept a Docker-compatible kill request while attach is backpressured and wait is outstanding. Route by active generation and keep HTTP parsing off the vCPU. Test stale IDs, duplicate requests, disconnect, completion racing cancellation and shutdown with a pending request. Verify client-visible stream bytes and exit status through a real socket. Measure request ingress through wait response and compare steady streaming with 6c.

**Implemented for the two-job fixture.** Use the 5z command with `-Dbulk-policy=clients -Dbulk-rounds=6` replacing its round count. The signed probe creates a private directory and prints the Unix socket path. A separate Python process drives the HTTP clients. For environments that deny pathname binding use `-Dbulk-policy=connected`. This supplies preconnected AF_UNIX streams to the same signed probe, bypassing bind, listen and accept. Repeat without `-Dwick-net=true` for isolated delivery. Add `-Dvm-recovery=true -Dbulk-rounds=1` in place of the normal round count to interrupt a pending kill, check for EOF without a success response and boot twice from the original seed.

**Contract.** Each automatically removed fixture receives create, attach, wait and start on distinct connections. The live producer is eligible for `POST /v1.52/containers/{id}/kill` with its full fixture ID and default SIGKILL, KILL, SIGKILL or 9. A different active peer returns 409, unknown IDs return 404 and unsupported signals return 400. The reader handles at most eight connections before giving up. It transfers one accepted descriptor and arrival time to the owner. The lifecycle worker checks exit 137, sends wait status and replies 204. A queued duplicate and a kill racing the survivor's final wait find retired IDs and return 404. Lifecycle acceptance remains serialized. This fixture requires a negotiated ring.

**Verification.** The client stops reading after 12 records so the next batch stalls. It verifies both surviving streams including alternating Docker headers, all sequence tags and the short tail, exit 7, both cancelled waits, attach disconnect, and shutdown with two saturated sockets. Tests exercise ambiguous HTTP framing, incorrect signals, partial reads and cancellation during shutdown. This sandbox denied pathname binding with EPERM. The hardware results below use the connected suite. Named socket discovery and Docker CLI interoperability remain unverified.

**Timing.** Both suites allow 10 ms before requesting cancellation. Host timing starts when the reader observes request bytes and ends after writing the wait response. Client timing starts before sending kill and ends after reading and validating the wait body. Steady throughput excludes lifecycle setup and the stalled first grant. It counts 508 batches of 16 KiB per surviving stream through the last full batch. The 6c silent replay drains and verifies locally. In the external suite the peer process reads independently, then compares the complete stream. CPU measurements cover the probe process only.

**ReleaseSafe results.** Six rotated rounds per workload, 12 boots and 24 cancellations per row. Steady throughput and process CPU are boot medians. Latency p95 uses nearest rank across both requests in every boot.

| Workload | Client | Steady MiB/s | Probe CPU ms | Host p95 µs | Client p50 µs | Client p95 µs | Client max µs |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Isolated | 6c silent | 630.9 | 40.3 | 209 | — | — | — |
| Isolated | External | 608.8 | 38.8 | 169 | 139 | 226 | 350 |
| Mixed | 6c silent | 364.3 | 87.0 | 306 | — | — | — |
| Mixed | External | 344.7 | 85.6 | 220 | 199 | 356 | 465 |

**Decision.** Keep the client path opt-in. Steady output was 3.5% lower in isolation and 5.4% lower with mixed devices. The external reader measured 602.8 and 342.8 MiB/s respectively. The client process pays some verification cost outside the host measurement. The results establish working cross-process cancellation under backpressure for this fixture. They do not establish a general latency advantage.

### 6e. Serve independently scheduled jobs through a persistent Wick socket

Remove the prescribed order of lifecycle requests. Keep a single guest warm across arbitrary arrivals within the two-job bound. Give each active generation its own attach, wait and kill state. Service control even while a client is sending a partial header or a different stream is saturated. Test both slot orders, concurrent duplicate kills, natural completion, disconnect and generation reuse. Bound request memory and shutdown time. Run a pinned Docker CLI workflow on the named socket when available and retain the connected-stream regression suite.

**Implementation.** The opt-in scheduled fixture serves up to 16 creates per boot with two resident slots. Exited jobs occupy a slot until removal unless auto-remove was requested. Each of 12 connections has an 8 KiB request buffer and incomplete requests expire after three seconds. Each job buffers at most 16 KiB of payload plus Docker framing. A disconnected reader releases its backpressure and Wick discards subsequent output for that stream. A local `POST /wick/shutdown` or the 90-second deadline starts orderly shutdown before the smoke alarm at 120 seconds.

Use the disposable kernel, modules and cache seed from 5z. The scheduled jobs use the read-only source fixture without network or job cache access.

```sh
zig build schedule-test -Doptimize=ReleaseSafe -Dsocket-pairs=true \
  -Dwick-replay=true -Didle-sample=true -Duio-module="$UIO" \
  -Duio-platform="$UIO_PLATFORM" -Dtree-groups=8 -Dfs-module="$MODULE" \
  -Dtree=true -Dtree-attrs=true -Dtree-plus=true -Dtree-entries=true \
  -Dwick-cache="$SEED" -- "$IMAGE"
```

**Hardware results.** Five ReleaseSafe runs each exercised six jobs in one guest over inherited Unix streams. The client checked reverse starts, capacity conflicts, partial headers, saturated readers, exact output including the short tail, duplicate kills, stale IDs after reuse, late waits and natural exit after disconnect. With both final readers stalled, the interval from shutdown request through acknowledgement and both wait replies measured 0.661 ms median and 1.302 ms maximum. Guest teardown was verified separately and excluded from timing. The 6d mixed connected regression also passed.

Omit `-Dsocket-pairs=true` to exercise bind, listen, accept and Docker 29.10.2 (build 57d3ebd50e) running `docker wait` with API 1.52. The sandbox returned EPERM at bind, so this path remains unverified.

### 6f. Run mixed workloads under the persistent Wick scheduler

Allow independent jobs to combine read-only sources, a guest-native writable cache and opt-in wick-local networking. Enforce per-job policy and reject conflicting writers before launch. Verify cache contents after cancellation and reuse, network isolation, and control progress under simultaneous filesystem activity and output backpressure. Measure throughput and cancellation latency against equivalent 6c and 6d workloads. Retain the connected regression and verify the named Docker CLI workflow on a host that permits binding.

**Implemented for the fixture.** Add `-Dwick-net=true` to the 6e command. The nine-job run starts a cache-only writer before any source-only job. After publishing a valid artifact the writer stages a partial replacement and stalls on an unread socket. The client checks HTTP 409 on a competing start, kills the writer, then retries the same container. The successor validates the source and artifact digests, removes the abandoned staging name and publishes with exclusive creation, file sync, rename and directory sync. Two connected builds must each report 16 cache hits and together complete 2,048 UDP exchanges. Isolated jobs check for absent eth0 and no route to the peer. The test also rejects a network request without the build volume and checks the original source and seed after teardown.

**ReleaseSafe measurements.** Six connected runs each booted one guest. The client read 12 framed records, paused 10 ms, sent duplicate kill requests against the stalled peer and timed the first request through wait status 137. Reader throughput covers the remaining framed bytes after that wait. The 6c and 6d controls used the same kernel, modules, seed, tree settings and network option with `bulk-bench -Dbulk-policy=connected -Dbulk-rounds=3` in place of `schedule-test -Dsocket-pairs=true`.

| Mixed workload | Host steady MiB/s | Reader MiB/s | Host cancel µs | Client wait µs |
| --- | ---: | ---: | ---: | ---: |
| 6c silent | 314.5 | — | 201 | — |
| 6d connected | 296.0 | 296.7 | 226 | 304 |
| 6f scheduled | — | 155.9 | — | 306 |

These are medians. Scheduled client waits ranged from 150 to 503 µs. The 6d control rotates victims across two boots per probe. The scheduled timing samples one warm-cache retry per boot with the victim still attached. Inherited streams add polling work for future connections. The reader gap warrants investigation before changing defaults. A three-run trial widening grants from 16 to 64 KiB yielded 154.0 versus 171.5 MiB/s for the original size. Keep one 16 KiB batch per job. The named socket still failed at bind with EPERM before the pinned CLI could connect.

### 6g. Recover scheduled throughput while keeping cancellation responsive

Measure time spent polling, handing off to the worker, snapshotting and draining attach data. Separate inherited descriptor costs from the named listener. Match cache state, victim order and measurement boundaries across scheduled and 6d clients. Compare a bounded readiness strategy against the current poll loop with both readers active, one saturated, and partial headers outstanding. Keep the lower-memory path unless repeatable measurements justify a change. Report throughput, CPU time, memory and tail cancellation latency, and exercise the named Docker CLI workflow where binding is permitted.

**Implemented for the scheduled fixture.** Use the 6e command with `schedule-bench` replacing `schedule-test` and add `-Dwick-net=true -Dbulk-rounds=6`. Omit `-Dsocket-pairs=true` to run the named listener separately. The 6e and 6f regression commands use the bounded policy. The transport and readiness policy are recorded with each summary.

Each round alternates policy order. Each probe boots twice on a disposable disk, verifying 15 then 16 hits in the first boot and 16 then 16 on restart. Both clients kill victims 1 and 4, leaving the first attached and dropping the fourth. Both time the same 12-record prefix, 10 ms dwell, duplicate kill through wait status 137 and subsequent framed reader bytes. Only the fixed 6d fixture rejects a kill targeting the healthy peer, so its extra peer probes stay outside the timing windows. Scheduled boots also drain two full streams with a partial HTTP header pending, complete that request and shut down. The 6d control ends with two blocked jobs instead. Compare CPU only between scheduled policies.

**Apple Silicon ReleaseSafe results.** Inherited streams, six rounds, 12 boots and 24 timed kills per policy. Rates, CPU, resident memory and p50 are medians. The p95 uses nearest rank. Dual throughput combines both readers.

| Policy | Reader MiB/s | Dual MiB/s | CPU ms | Resident MiB | Wait p50 µs | p95 µs | Max µs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Original poll-all | 178.1 | 226.9 | 221.2 | 85.40 | 223 | 371 | 525 |
| Narrow | 269.2 | 394.8 | 158.0 | 85.41 | 203 | 270 | 282 |
| Bounded | 338.0 | 382.6 | 145.8 | 85.44 | 238 | 534 | 1,071 |
| 6d connected | 337.5 | — | — | 85.44 | 234 | 330 | 379 |

**Where the time went.** From poll-all to bounded, median nonblocking scans per boot fell from 2,184 to 709. Time in those calls fell from 15.60 to 7.04 ms, draining from 11.10 to 5.05 ms, submission to worker wakeup from 12.77 to 8.81 ms and snapshotting from 1.04 to 0.88 ms. Blocking polls are excluded from scan time. The first boot polls 34 additional inherited streams reserved for restart. Its original scan averaged 10.61 µs versus 3.98 µs on restart (median across rounds). Cache state also changes. Neither value predicts the cost of polling one named listener.

**Decision.** Use bounded for scheduled replay. Both optimized policies request 65,664 socket send bytes per attach and skip up to three scans while output flows, checking a 150 µs elapsed budget between grants. A stalled or detached peer forces polling. Narrow keeps 16 KiB grants. Bounded gives a lone job four batches, uses a single shared 48 KiB remainder buffer and polls after every burst. The extra storage buys 26% more single-reader throughput over narrow. Both benchmarks reserve the buffer in the same binary. Keep narrow as a latency control. The higher p95 and small sample count preclude a tail-latency claim. These are fixture results with inherited streams.

### 6h. Make scheduled cancellation interrupt a stalled guest producer

Integrate the independent cancellation path with arbitrary scheduled generations. Exercise a silent child, partial stdout and stderr records, a slow reader and a healthy peer while a grant is outstanding. Preserve ownership of copied data, reject stale and duplicate kills, and verify shutdown and reset before reusing either slot. Compare tail latency, CPU and throughput with 6g under the same cache states and victim order. Keep the named Docker CLI check open until a host permits binding.

**Implemented for the scheduled fixture.** PID 1 uses a 250 µs raw Linux ppoll budget and at most 16 pipe reads per attempt. A parked event carries the first sequence and unpublished byte count in the existing 16-byte header. Wick checks control before one immediate retry, then waits at least 1 ms between repeated attempts on the same grant. A ready HTTP connection can wake that wait. These are scheduling budgets. Guest execution and host wakeups can exceed them. The existing 6d independent reader remains available for comparison.

Use the 6e command with `-Dwick-net=true` for 13 jobs or omit networking for ten. Add `-Dvm-recovery=true` to reset after a partial stderr transfer with kill pending, verify EOF without an acknowledgement, then boot on a fresh disk. The recovery run also shuts down with one parked and one unread stream. Only interruptible source fixtures accept the single Cmd tokens `silent`, `pause_out`, `pause_err` and `delayed`. Checkpoints at 0, 137 and 4,233 bytes exercise silence, partial stdout and partial stderr. A fourth producer resumes after a delay while the first is stalled. The reader checks every framed byte including the short tail. Other commands and cache mounts combined with those tokens are rejected.

**ReleaseSafe measurements.** Repeat the 6g `schedule-bench` command. The comparison now runs bounded, interruptible, stalled and 6d clients in alternating order. Six rounds using inherited Unix streams gave 12 boots and 24 cancellations per policy. Cache states, victim order and client measurement boundaries follow 6g. Stalled uses the interruptible path with silent and partial stderr victims. CPU is per scheduled boot, including the dual-reader trial omitted by 6d.

| Policy | Reader MiB/s | Dual MiB/s | CPU ms | Wait p50 µs | p95 µs | Max µs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 6g bounded | 367.6 | 405.8 | 133.8 | 208 | 907 | 1,009 |
| Interruptible | 334.2 | 419.3 | 131.9 | 190 | 1,109 | 1,143 |
| Stalled | 339.6 | 423.3 | 125.6 | 158 | 254 | 466 |
| 6d connected | 343.3 | — | — | 236 | 339 | 648 |

**Decision.** Use interruptible grants for scheduled jobs. A silent producer can now be cancelled while a healthy peer continues. The cost in this run was 9.1% lower single-reader throughput with ordinary producers and a higher p95. Keep bounded as a control. The sample is too small to establish a latency guarantee. The fixture still expects fixed record order and output length.

### 6i. Stream variable-length output from source-driven jobs

Run a guest source-tree inspection alongside a cached build in one warm guest. Allow either stdout or stderr to produce first, short writes across grants, an empty stream and natural EOF without a predetermined byte count. Preserve per-stream order, validate lengths before host snapshots and report exit only after both streams drain or cancellation is confirmed. Exercise a blocked reader, a host edit between runs, stale publications and slot reuse. Compare metadata time, control latency, CPU and bulk throughput with the fixed-record controls.

**Implemented for the interruptible scheduler.** The fixture accepts three additional single-token commands. `inspect` writes a diagnostic on stderr then verifies the mounted source tree. `build` requires the writable Wick volume and emits only stdout while generating or verifying the cached table. `relay` sends the same binary workload as the fixed producer through the variable path. These commands exercise the fixture image only. A grant carries up to four chunks of 1–16,384 bytes for a lone producer or one chunk with two running jobs. Each job can publish at most 65,535 chunks, reserving the last sequence for EOF. No new payload buffer is allocated. Generation checks, sequence checks and a complete length pass precede the host snapshot.

Use the 6e command with `stream-test` replacing `schedule-test`, plus `-Dwick-net=true -Dbulk-rounds=6` for the measured configuration. Networking is available to the VM but these jobs stay isolated. Each arm boots a disposable guest and runs ten jobs. Both arms verify the same source tree, cache, host edit and exit statuses. Only the blocked producer and timed bulk producer switch between fixed and variable output. The client checks the ordered bytes of each pipe independently of chunk boundaries.

The first build runs alongside an inspection. The next build must hit. An atomic same-size edit changes the input constant from 0 to 7. The original trial waited 10 ms. Since 6j the client immediately requests the next build, which must replace the artifact and its successor must hit. A strict inspection of the changed tree must now exit 124 with only stderr. Another inspection must finish while a bulk reader is blocked, and the blocked job's wait response must remain incomplete until cancellation.

**ReleaseSafe results.** Six alternating rounds on inherited Unix streams with 96 source files. Walk times are medians of ten warm directory, stat, open, read and content verification passes per inspection. Paired means the client started a build during the inspection, with no guarantee that it overlapped every pass. CPU covers the entire scheduled workload. Bulk throughput counts payload bytes from the start of client drain through EOF. Kill time covers request through acknowledgement and wait status 137.

| Bulk transport | Walk alone ms | Paired walk ms | CPU ms | Kill µs | Reader MiB/s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fixed | 8.04 | 7.33 | 344.0 | 547 | 719 |
| Variable | 7.99 | 7.94 | 335.2 | 489 | 849 |

**Decision.** Keep the bounded four-slot publication. The initial single-read prototype measured 111 MiB/s against 646 MiB/s fixed in one trial. An earlier six-round batched run measured 944 versus 936 MiB/s. The variation is large enough that these results support keeping batching without claiming a general speed advantage. Retain the fixed path for regression tests. Named-socket Docker verification remains open because bind returned EPERM.

### 6j. Measure and tighten edit-to-build visibility on shared source trees

Run repeated same-size overwrites, atomic replacements, creates, renames and removals while the guest stays warm. Start each inspection or build immediately after the host operation without a fixed sleep. Verify returned contents and build cache keys, including negative lookup invalidation and directory changes. Measure time to observe edits, metadata calls and CPU with the current TTLs and a strict control. Preserve read-only export confinement and exercise concurrent scans, blocked readers and shutdown. Choose a cache policy from the measured correctness and latency tradeoffs.

**Implemented.** Run the 6e command with `edit-test` replacing `schedule-test` and add `-Dwick-net=true -Dbulk-rounds=6`. One signed binary rotates three TTL configurations across disposable guests, overriding the two tree TTL flags. Each guest runs two concurrent 96-file scans, then an unread relay alongside the edit job. Shutdown must terminate the blocked job with status 137 and release the VM. The client checks the seed hash and final source contents and timestamps against the expected host edits.

The guest primes names and directory contents before each ready message. After a host operation the client advances one byte in a separate file already open for direct reads. The guest immediately checks the affected paths, including missing names, and enumerates the exact package contents. Source edits also check size and a controlled modification time. The probe counts failed first observations and bounds retries. Both zero-name policies must pass on the first attempt. The build runs after a matching inspection. Each source change must rebuild and unrelated edits must hit. Reopening the artifact verifies its source key, output digest and all 65,536 values.

**ReleaseSafe results.** Six rounds per policy on inherited Unix streams, four cycles of five operations per guest. Counts and CPU cover the whole scheduled run including scans and marker polling. Times are medians of per-guest medians. Observation and build times run from host edit completion to receiving the corresponding guest message, including signaling and stream delivery. Build time includes inspection and mixes hits and rebuilds. Artifact verification follows the build message.

| Name / attribute TTL | Stale first checks | LOOKUP | GETATTR | CPU ms | Warm scan ms | Observation ms | Build report ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 / 0 | 0/120 | 4,723 | 9,263 | 536 | 30.85 | 1.865 | 1.993 |
| 0 / 1 ms | 0/120 | 4,723 | 290.5 | 421 | 22.37 | 0.556 | 1.528 |
| 1 ms / 1 ms | 75/120 | 349.5 | 141 | 218 | 9.87 | 2.078 | 2.367 |

**Decision.** Use zero name validity and 1 ms attributes for `stream-test`. The faster cached walks came with stale checks on 23 overwrites, 20 replacements, 13 renames and 19 removals. All creates passed. A stale check can mean stale metadata alone. Keep both TTLs zero by default for general exports. These measurements cover fresh pathname access on a small tree and a fixture build. They do not establish coherence for held descriptors or performance against Kiri.

### 6k. Reduce the cost of fresh path lookups

Profile zero-name-TTL walks on small and descriptor-pressure trees. Separate host path resolution, metadata syscalls, queue service and guest round trips. Implement and compare a bounded optimization for the largest measured cost. Preserve confinement and fresh lookup semantics under same-name replacement, directory replacement and eviction. Repeat the 6j correctness matrix and report warm scan latency, CPU, request counts and peak descriptors alongside the unchanged control.

**Implemented and measured.** With zero name validity, Linux still issued two file lookups per visit after READDIRPLUS. Demand-only mode uses plain READDIR and keeps the confined root-relative open and identity check on every lookup. The worker can poll for a limited burst after a LOOKUP. Each subsequent LOOKUP renews an eight-request budget including itself. A missed poll window, a short header or reset ends the burst. The worker reads the staged opcode before publishing completion. Ownership of queues, buffers and shutdown stays unchanged.

The large plain directory exposed a pagination failure. Linux v6.8 `fs/fuse/readdir.c` advances the directory position only for names accepted by the caller. Each of eight streams now retains at most one 4 KiB plain reply and 128 record boundaries. A partial consumer can resume on complete entries without moving the underlying directory cursor or acquiring new references. Older nonzero offsets are rejected. Tests cover short buffers, invalid offsets and replacement of a directory while an old lookup remains live.

**Reproduce** with matching disposable tree-host fixtures from 5h. Use 8 groups and zero pins for the small case. The pressure case holds 120 guest files open across eleven walks. Each size uses one signed binary, three traced boots and six alternating rounds without clocks in the request path.

```sh
zig build lookup-bench -Doptimize=ReleaseSafe -Dtree=true -Dtree-groups=128 \
  -Dtree-pins=120 -Dfs-root="$TREE" -Dfs-module="$MODULE" \
  -Dtree-attrs=true -Dtree-plus=true -Dtree-spin=2048 -- "$IMAGE"
```

For host and guest operation profiles replace `lookup-bench` with `linux-smoke`, replace `-Dtree-spin=2048` with `-Dtree-profile=true -Dtree-handoff=true` and append either `0 1` or `demand=2048 1` after the image. Timing includes instrumentation. The guest reports elapsed stat, open and positional read calls including any associated kernel work. The host measures confined opens separately from fstat and identity matching. These intervals overlap.

**Apple Silicon ReleaseSafe medians.** Warm time covers a complete verified walk. CPU is child process user plus system time for the whole boot, including the guest-local control. Submissions cover both queues. Peak descriptors count retained non-root node descriptors. All arms use zero name validity and 1 ms attributes.

| Files | Directory and worker | Warm ms | CPU ms | Submissions | Peak descriptors | Evictions |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 96 | PLUS, parked | 15.08 | 542 | 9,252 | 13 | 0 |
| 96 | Plain, parked | 13.37 | 522 | 8,071.5 | 3 | 0 |
| 96 | Plain, burst | 10.03 | 543 | 8,025 | 3 | 0 |
| 1,536 | PLUS, parked | 233.96 | 3,423 | 143,662.5 | 128 | 7,630 |
| 1,536 | Plain, parked | 206.25 | 3,034 | 126,168.5 | 128 | 128.5 |
| 1,536 | Plain, burst | 154.83 | 3,356 | 125,556.5 | 128 | 130 |

**Diagnostics.** Each cell compares PLUS parked with plain burst. Queue, service and delivery are mean µs per submission from the handoff trace. Guest times are mean µs per file across eleven walks from separate profiled boots. Host totals in ms cover ten warm walks.

| Files | Queue | Service | Delivery | Guest stat | Guest open | Guest read | Demand open ms | Speculative open ms | Verify ms |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 96 | 4.30 → 0.26 | 5.99 → 3.39 | 2.67 → 2.69 | 45.9 → 41.1 | 56.4 → 39.5 | 19.4 → 10.5 | 25.7 → 20.9 | 10.4 → 0 | 1.36 → 0.85 |
| 1,536 | 4.63 → 0.73 | 5.60 → 4.03 | 2.84 → 3.15 | 50.7 → 38.2 | 61.4 → 35.6 | 18.5 → 9.2 | 451.6 → 339.8 | 182.3 → 0 | 23.3 → 12.6 |

The large workload kept all 32,000 warm demand opens and eliminated 16,640 speculative opens. The timing change for retained opens can include CPU scheduling and filesystem cache effects. A 512-iteration pilot was slower than plain parked on the small tree. The 2,048 limit comes from 5n. This comparison measures the combined policy against 6j and plain parked. It does not isolate burst polling from continuous post-request polling.

**Decision.** Use plain directories and bounded lookup polling for the Wick stream fixture. Keep general exports parked. Plain parked used the least CPU at both sizes. The 6j `edit-test` now adds a fourth arm, `fresh`. Over six connected rounds the three zero-name arms each passed 120 first checks and the cached control missed 85. Compared with 6j's attribute-only arm in the same run, median paired scan time fell from 22.28 to 17.17 ms and median host edit to build report from 1.472 to 1.150 ms. These are local fixture results.

### 6l. Compare realistic edit and build cycles against a guest-local tree

Measure repeated small edits followed by dependency discovery and incremental work on identical shared and guest-local source trees. Include an idle interval, a competing reader and a larger changed file. Compare parked, continuous post-request polling and lookup bursts at equal cache settings. Report latency distributions, CPU during idle and active phases, file operations and bytes transferred. Verify outputs and cache keys against a clean rebuild before selecting a default for intermittent work.

**Implemented.** Run the following with the disposable kernel and matching guest module from 5h. The driver creates its own temporary exports and requires no Wick seed. Each round rotates three policies on one signed probe. The benchmark-only device tree enables progress messages beyond the kernel's default userspace log rate limit (Linux v6.8 `kernel/printk/printk.c`).

```sh
zig build incremental-bench -Doptimize=ReleaseSafe -Dincremental=true \
  -Dfs-module="$MODULE" -Dbulk-rounds=6 -- "$IMAGE"
```

Each guest builds identical eight-package trees on initramfs and read-only VirtioFS. Each one-byte manifest names an earlier package or a root. A BLAKE3 key covers the manifest, parent key and twelve fixed-length inputs. A miss builds a byte-frequency table including the parent's output. Cached tables live in guest memory. This fixture models dependency discovery and invalidation without invoking a compiler. It deliberately rereads all inputs for content keys.

After warming both caches, the driver performs four passes. Each pass edits a 128-byte leaf, edits the root, edits the root again with a concurrent uncached reader, then replaces an entire 64 KiB leaf. The host atomically replaces a single input and signals completion through an already open marker outside the packages. Mount order alternates by pass. Each leaf must rebuild one package and each root all eight. Both caches must match a clean guest-local rebuild on every key and all 256 counters per package after each pair. The concurrent reader must independently agree. Pure tests also cover partial fan-out, cache corruption, invalid dependencies and short or long manifests.

**Measurement boundaries.** Guest latency starts after the edit handshake and ends at foreground build completion. It includes thread creation when competing. Active process CPU includes both readers through join, their comparison and progress signaling. Idle CPU covers the following 50 ms sleep including marker overhead. Host CPU clocks and VirtioFS submission counts are sampled on the vCPU at serial markers. Host editing, clean verification and initial warmup are outside those intervals. Counts may include trailing asynchronous releases. Each reader opens 104 files and consumes 77,704 payload bytes, including the manifests. With competition these figures double. Wire headers and reads to check EOF are excluded from payload bytes. The driver also prints per-boot backend counters including synchronization reads.

**Apple Silicon results.** Six ReleaseSafe rounds, 18 disposable boots and 576 timed foreground builds. Every shared row has 24 samples. Local rows pool 72 samples across the same boots. All shared runs use plain directories, zero name validity and 1 ms attribute validity. Continuous polls up to 2,048 iterations after each request. Burst applies the same cap within the 6k lookup window. Neither polls indefinitely. P95 is nearest rank. CPU and requests are medians per interval.

| Edit | Policy | Median ms | P95 ms | Active CPU ms | Idle CPU ms | Requests |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Leaf | Local | 0.50 | 0.57 | 0.54 | 0.116 | 0 |
| Leaf | Parked | 15.17 | 28.98 | 16.80 | 0.189 | 839 |
| Leaf | Continuous | 11.48 | 14.37 | 19.35 | 0.196 | 837 |
| Leaf | Burst | 10.97 | 35.30 | 18.48 | 0.183 | 837 |
| Root | Local | 0.60 | 0.71 | 0.63 | 0.114 | 0 |
| Root | Parked | 15.02 | 28.50 | 16.67 | 0.169 | 839 |
| Root | Continuous | 11.61 | 16.86 | 19.67 | 0.199 | 837 |
| Root | Burst | 12.15 | 28.43 | 19.12 | 0.172 | 838 |
| Competing | Local | 0.78 | 1.58 | 1.51 | 0.162 | 0 |
| Competing | Parked | 22.53 | 43.48 | 29.27 | 0.178 | 1385.5 |
| Competing | Continuous | 16.95 | 21.94 | 30.05 | 0.166 | 1402.5 |
| Competing | Burst | 17.95 | 40.26 | 30.99 | 0.158 | 1404 |
| Large | Local | 0.61 | 0.71 | 0.65 | 0.147 | 0 |
| Large | Parked | 16.19 | 27.07 | 17.60 | 0.192 | 839.5 |
| Large | Continuous | 11.64 | 14.67 | 19.42 | 0.231 | 837 |
| Large | Burst | 11.61 | 30.77 | 19.21 | 0.199 | 837.5 |

**Repeat and decision.** A second six-round run on the same binary verified another 576 timed builds. For leaf, root, competing and large edits respectively, continuous p95 was 12.65, 13.79, 19.19 and 14.83 ms. Burst p95 was 18.36, 23.88, 35.55 and 27.51 ms. The continuous policy had the lowest shared p95 in every case in both runs. The small samples establish a direction for this fixture, with no tail guarantee. It also used more active CPU than parking. Idle CPU was small relative to 50 ms in all modes and includes UART overhead. No energy result is implied.

Default to the bounded 2,048 polls after every request for `-Dwick-intermittent=true -Dtree-attrs=true` with plain directories and zero name TTL. Explicit `-Dtree-spin=0` still parks. The general export and 6k streaming defaults remain unchanged. These timings cover synthetic incremental work on a single vCPU. They exclude editor latency and real compilation. Even with polling, a shared leaf build took about 22 times as long as local. One changed leaf still forced opening all 104 files.

### 6m. Avoid full source rereads for a single edit

Prototype a bounded change journal for the controlled edit fixture. Stage a guest-local copy from the confined read-only export, transfer only changed inputs on warm cycles and invalidate downstream package keys. Compare against direct VirtioFS and local controls, accounting for initial sync, resident memory, transferred bytes, idle and active CPU, median and tail latency. Detect missing or out-of-order generations, directory replacement and journal overflow. Rescan before acknowledging a build when completeness is uncertain. Verify every result against a clean rebuild, including a change during sync and teardown with work pending. Keep the explicit fixture journal separate from any future macOS watcher guarantee.

**Implemented in the 6l fixture.** Use the same `incremental-bench` command. Each guest rotates three builds after each of the sixteen edit handshakes. Direct VirtioFS and the independent guest-local tree keep the 6l content scan. The third build synchronizes a private initramfs directory and tracks which packages need new content keys. Timing includes synchronization and foreground build work. The 50 ms idle intervals and clean rebuild checks follow the same boundaries as 6l. Host editing and journal publication precede the handshake.

**Fixture journal v1.** One cooperating writer atomically replaces `.journal` with a busy record before editing, then publishes one stable batch and signals the guest. The fixed 26 bytes contain a little-endian u32 head generation, u8 state, u8 count and four slots of little-endian u32 generation and u8 file ID. State 0 permits deltas, 1 indicates an active writer, 2 reports a directory replacement and 3 reports overflow. File IDs select one of the 104 known inputs. No path is supplied by the journal. The export retains its pinned root, read-only permissions and confined opens.

The guest accepts only a contiguous sequence following the last successful generation and coalesces duplicate file IDs. It rereads the journal after copying. A changed snapshot forces a full pass. Busy or racing writers have an eight-attempt budget. An unreadable journal, wrong input length or exhausted budget fails the run. The mirror has one owner and readers start only after synchronization. Cancellation invalidates the generation and the next attempt must copy all files. The guest tracks manifest edges and rehashes a package if its own files changed or its parent's key changed. A leaf edit reads just its manifest and twelve parts locally. The root still invalidates all eight packages.

**Correctness.** After each timed trio the guest compares every key and output table to a clean build from the independent local tree. Each boot then forces a skipped generation, reversed batch, directory replacement and five edits overflowing four slots. Each must copy all 104 inputs. A second edit replaces the just-copied file during synchronization and adds a change in another package. That case must copy 105 inputs including the discarded first copy. All five recovery builds must agree with fresh direct builds. The last two-input sync is interrupted after one copy and the guest tears down without publishing it. Pure tests also cover restart after cancellation, duplicate and invalid IDs, stuck writers and dependency rewiring.

**Limits.** Only the fixture writer knows all changes. The directory replacement signal is explicit. Unannounced host mutations and arbitrary new filenames are outside the protocol. The measurements do not establish macOS watcher completeness or a general bind mount implementation.

**Apple Silicon ReleaseSafe results.** Six rounds per policy. The staging interval covers creation of the eight package directories, 77,704 input bytes and two 26-byte journal reads after the direct control has warmed the filesystem. VM residency is the change in resident pages of the guest RAM mapping sampled with `mincore` at serial boundaries. This coarse measure includes unrelated guest activity and excludes other host process memory.

| Worker | Stage ms | Stage CPU ms | Requests | Median resident change KiB |
| --- | ---: | ---: | ---: | ---: |
| Parked | 15.51 | 21.87 | 852.5 | 104 |
| Continuous | 11.25 | 24.64 | 850 | 112 |
| Burst | 12.09 | 25.80 | 850.5 | 112 |

Warm results below use the 6l continuous policy for both shared paths. The driver also prints parked and burst results. Each shared row has 24 samples and local rows pool 72. CPU and request counts are medians. Transferred bytes count the source payload and both journal reads for the mirror, including any competing reader's shared payload for direct runs. They exclude protocol framing and the edit handshake. The competing reader works entirely on the synchronized tree in the mirror arm.

| Edit | Path | Median ms | P95 ms | Active CPU ms | Idle CPU ms | Requests | Transferred bytes |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Leaf | Local | 0.539 | 1.585 | 0.584 | 0.123 | 0 | 0 |
| Leaf | Direct | 10.917 | 22.576 | 18.682 | 0.216 | 837 | 77,704 |
| Leaf | Mirror | 0.469 | 1.110 | 0.757 | 0.202 | 20 | 180 |
| Root | Local | 0.674 | 1.937 | 0.720 | 0.147 | 0 | 0 |
| Root | Direct | 11.376 | 30.067 | 19.122 | 0.213 | 837 | 77,704 |
| Root | Mirror | 1.030 | 2.927 | 1.323 | 0.219 | 20 | 180 |
| Competing | Local | 0.856 | 4.517 | 1.599 | 0.182 | 0 | 0 |
| Competing | Direct | 16.738 | 37.239 | 29.894 | 0.201 | 1415 | 155,408 |
| Competing | Mirror | 1.247 | 4.212 | 2.246 | 0.168 | 21 | 180 |
| Large | Local | 0.662 | 1.419 | 0.708 | 0.125 | 0 | 0 |
| Large | Direct | 11.129 | 28.831 | 18.992 | 0.218 | 837 | 77,704 |
| Large | Mirror | 0.763 | 2.361 | 1.091 | 0.203 | 20 | 65,588 |

**Decision.** Keep the mirror as an experimental build path. A warm leaf dropped from 837 to 20 submissions with the continuous policy. Its median was slightly below the local control because the mirror also skipped seven clean packages while the control scanned them all. This measures the combined synchronization and invalidation strategy. The stage cost alone exceeds one direct leaf build. Keep direct mounts available for one-shot reads and workloads without a reliable change boundary. No real compiler, editor notification latency or general-purpose mount behavior has been measured.

### 6n. Validate host change discovery with independent writers

Replace the benchmark writer's explicit change list with a host-side detector for a disposable export. Give an independent editor no knowledge of the journal. Compare a bounded scan with macOS change notifications plus reconciliation, including elapsed time from editor completion to verified build. Exercise same-size edits with restored timestamps, atomic saves, renamed directories, coalesced events, dropped history, root replacement and edits during initial staging. Require conservative recovery when a complete generation cannot be established. Keep watcher ownership, cancellation and overflow explicit. Report detection delay, warm build latency, first sync cost, memory and active and idle CPU alongside the explicit journal control. Preserve read-only confinement and direct mount semantics.

**Implemented in the disposable fixture.** A separate Python editor process receives an edit prompt and returns only a completion timestamp. It neither reads nor writes the journal. A build request follows each completed edit and the editor remains quiescent until the next prompt. This gives the detector a stable boundary. It does not model continuous unsynchronized writing. The explicit control uses known fixture IDs. The scan and notification paths receive no list of changed files.

```sh
python3 -B guest/discovery_test.py
zig build discovery-bench -Doptimize=ReleaseSafe -Ddiscovery=true \
  -Dfs-module="$MODULE" -Dbulk-rounds=6 -- "$IMAGE"
```

**Host ownership.** The build driver owns the pinned export descriptor and all subscriptions. It consumes pending events synchronously at the build boundary. The full scan hashes all 104 fixed inputs. The notification arm uses macOS 27.2 SDK `sys/event.h` EVFILT_VNODE with EV_CLEAR on 104 inputs and eight directories. It checks every directory identity and retained file stamp, reopens candidates on file and directory events and hashes notified files even if timestamps match. Reopens start at the export root with O_RESOLVE_BENEATH and O_NOFOLLOW_ANY from `sys/fcntl.h`. It rejects nonregular inputs and unexpected lengths. Atomic replacements get new subscriptions. No hints trigger a complete content scan. A lost queue, directory replacement or journal overflow requires the guest to recopy all inputs. An export-root identity mismatch stops publication. The queue closes before watched descriptors, including after partial registration. A per-trial deadline terminates both children on a stall.

**Checks.** The guest prepares an independent clean reference before each measured edit. The four cases restore timestamps after an in-place leaf write, atomically replace the root package input, issue 33 same-file writes before one build and replace a 64 KiB input. All warm cases must copy one input and match every reference key and output. Each trial next restarts initial staging and replaces the first input after it was copied. The journal must change and the guest must copy all 104 files again. A renamed package, a deliberately closed subscription before an edit and five simultaneous changed inputs then force three more full passes. Each recovery build must match a clean direct build. Finally the editor replaces the export root. The host rejects it and signals teardown through the original open marker without issuing another build.

**Timing boundaries.** CLOCK_UPTIME_RAW timestamps are checked against the editor request interval in both processes. Detection runs from editor completion through the driver receiving the timestamp and reconciling the change set. Verification runs from the same origin through journal publication, marker delivery, guest sync, build, comparison and receipt of the guest's idle marker. Guest build time starts after the marker and includes sync and comparison. CPU figures are process times. Driver active CPU covers reconciliation and publication. VM cycle CPU starts before the editor runs, so it includes waiting for the marker. Idle includes marker overhead during a 50 ms guest sleep. The driver uses a fresh process per trial to separate peak RSS. Guest residency is the change in resident pages of the VM mapping during staging. These memory measures do not account for kernel watch storage.

**Apple Silicon ReleaseSafe.** Six rotating rounds, 18 boots and 288 timed builds with 2,048 bounded polls after each VirtioFS request. Stage and startup values are medians across six boots per policy. Setup covers detector baseline construction and registration before the VM starts. Guest first sync covers the initial stable mirror copy after the direct control has warmed the export.

| Policy | Detector setup ms | Guest first sync ms | Stage CPU ms | Guest delta KiB | Driver peak MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| explicit | 0.00 | 10.14 | 23.18 | 112 | 15.70 |
| scan | 2.01 | 11.86 | 25.23 | 112 | 15.71 |
| kqueue | 2.13 | 16.13 | 29.75 | 112 | 15.67 |

Each row has 24 builds. Times are medians except for nearest-rank p95. Driver CPU is in µs and VM CPU is in ms.

| Edit | Policy | Detect µs | Build ms | Verified ms | Verified p95 ms | Driver active µs | Driver idle µs | VM cycle ms | VM idle ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| restored | explicit | 20 | 0.41 | 0.87 | 1.76 | 324 | 47 | 1.81 | 0.23 |
| restored | scan | 2349 | 0.48 | 3.46 | 5.70 | 2628 | 58 | 6.23 | 0.23 |
| restored | kqueue | 514 | 0.46 | 1.47 | 2.53 | 825 | 54 | 3.05 | 0.23 |
| atomic | explicit | 21 | 1.03 | 1.45 | 2.37 | 265 | 49 | 2.82 | 0.18 |
| atomic | scan | 2207 | 1.07 | 4.16 | 5.49 | 2513 | 60 | 7.54 | 0.22 |
| atomic | kqueue | 697 | 1.03 | 2.21 | 3.50 | 958 | 52 | 4.07 | 0.22 |
| coalesced | explicit | 19 | 0.38 | 0.84 | 2.08 | 316 | 49 | 1.92 | 0.19 |
| coalesced | scan | 2325 | 0.43 | 3.56 | 5.66 | 2650 | 53 | 6.30 | 0.21 |
| coalesced | kqueue | 510 | 0.45 | 1.43 | 2.74 | 764 | 51 | 2.87 | 0.22 |
| large | explicit | 21 | 0.70 | 1.13 | 1.99 | 262 | 50 | 2.63 | 0.22 |
| large | scan | 2166 | 0.69 | 3.51 | 6.31 | 2430 | 52 | 6.53 | 0.25 |
| large | kqueue | 821 | 0.70 | 2.21 | 3.21 | 1102 | 53 | 4.23 | 0.26 |

**Decision.** Keep kqueue plus reconciliation as the small-tree prototype. It had lower warm medians, p95 and active CPU than the full scan across all four cases. It paid a higher first-sync median and retained 112 vnode watches, with a temporary descriptor during replacement. The driver still checks every file stamp at each build. Memory results are too coarse to estimate bytes per watch. These Python host fixtures establish correctness and cost for a fixed set of inputs with an explicit build boundary. They do not provide asynchronous watcher delivery, general tree synchronization or a new bind mount default.

### 6o. Scale change discovery beyond one descriptor per input

Implement a bounded native Zig host detector and compare it with the 6n controls on 96, 1,536 and 4,608 source files. Explore a directory-level change feed with dirty-subtree reconciliation and explicit resource limits. Include in-place edits that leave the directory listing unchanged, newly created and removed files, changes across directories, queue loss and edits while reconciling. Require a verified generation or a conservative retry before a build proceeds. Measure editor-to-verified-build latency, CPU, memory, retained descriptors and work per change as tree size grows. Preserve direct export confinement and cancellation with pending events.

**Implemented in the scale fixture.** Run on Apple Silicon with the matching guest kernel and VirtioFS module. The benchmark creates a disposable tree for every guest. The per-file control alone raises its subprocess soft descriptor limit to 5,024 when needed for the largest trial. The parent limit is unchanged.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE"
```

**What scales.** The independent editor and reference builder run in Python. The pinned-root detector runs in a separate native Zig process. The four arms use the explicit edit list, confined content scans, file and directory vnode subscriptions, or one subscription per package directory. These reproduce the 6n policy choices on a new workload. The two watch arms rehash all twelve known slots in a notified package. The file arm checks retained descriptor stamps elsewhere. The directory arm uses `getattrlistbulk` to compare file IDs and change times in unnotified packages, so a write with a restored mtime can be discovered without a directory notification. A full set of twelve unique entries ends that package's metadata scan. Metadata probes are still linear in package count. All payload opens use the original root with O_RESOLVE_BENEATH and O_NOFOLLOW_ANY. The queue closes before retained descriptors, including on failed initialization.

**Limits and recovery.** The owner handles at most 384 groups, twelve named inputs per group, 128 bytes each. A 64-event drain reaching capacity, revoked watch or displaced directory discards the subscriptions and forces a full baseline. One pass can emit eight IDs before falling back to a full index. A second drain catches late events. Three attempts bound reconciliation. The driver checks a delta against the independent expected ID set before signaling the guest. The guest rejects stale generations, unsorted or invalid IDs and an incorrect final key. Uncertainty stops the trial or forces a full pass. This fixture assumes quiescent boundaries and a known namespace. Its independent oracle cannot be assumed to exist for arbitrary host writers.

**Verification.** Fixture v2 builds a content-addressed index in the guest. SHA-256 covers each input, each ordered group of twelve file keys and the ordered package keys. Missing inputs have a reserved zero key. A fixed 52-byte batch carries the little-endian u16 group count, u8 generation, u8 change count (255 for full), eight little-endian u16 IDs and the clean reference key. The independent driver computes all reference keys before boot. The guest reads actual inputs from the read-only export and recomputes only affected packages and the root. The benchmark measures an index build, not compilation or a full source mirror.

Each guest runs four cycles of a timestamp-restored overwrite, atomic save, removal, cross-package rename and creation. Then it discards history and rebuilds. A final editor save occurs after the first package has been inspected. Watch modes must detect that late replacement and retry. The scan control receives an explicit invalidation at the barrier. Both recoveries must produce the clean full index. The driver stops the detector with another edit pending. Pure checks cover malformed packed records, duplicate names, failed registration, root replacement, symlinks, history loss and invalid guest batches.

**Apple Silicon ReleaseSafe results.** One boot per size and arm, twenty warm edits each. Times in ms are medians except nearest-rank p95. Detection spans editor completion through the validated ID list. Verified time ends when the driver receives the guest confirmation. Detector CPU covers one native reconciliation. VM CPU includes polling from the edit prompt through confirmation. The explicit control has no detector process. Watches count retained source descriptors, excluding the pinned root, queue, transient probes and control pipes. Probes count stamp checks outside dirty packages and exclude the opens and fstats of hashed inputs.

| Files | Policy | Watches | Probes | Files hashed | Detect | Verified | P95 | Detector CPU | VM CPU |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 96 | explicit | 0 | 0 | 0 | 0.01 | 0.66 | 1.40 | 0.00 | 1.16 |
| 96 | scan | 0 | 0 | 96 | 1.75 | 3.38 | 5.51 | 1.59 | 4.47 |
| 96 | vnode | 104 | 84 | 12 | 0.54 | 2.02 | 2.27 | 0.42 | 3.20 |
| 96 | directory | 8 | 7 | 12 | 0.82 | 2.51 | 3.12 | 0.65 | 3.38 |
| 1,536 | explicit | 0 | 0 | 0 | 0.03 | 1.34 | 1.97 | 0.00 | 2.43 |
| 1,536 | scan | 0 | 0 | 1536 | 24.69 | 26.01 | 29.00 | 24.45 | 45.09 |
| 1,536 | vnode | 1664 | 1524 | 12 | 1.73 | 3.01 | 3.80 | 1.63 | 5.43 |
| 1,536 | directory | 128 | 127 | 12 | 5.99 | 7.84 | 9.95 | 5.74 | 13.28 |
| 4,608 | explicit | 0 | 0 | 0 | 0.02 | 1.23 | 1.78 | 0.00 | 2.30 |
| 4,608 | scan | 0 | 0 | 4608 | 77.72 | 79.17 | 94.82 | 74.91 | 128.32 |
| 4,608 | vnode | 4992 | 4596 | 12 | 4.46 | 5.49 | 6.25 | 4.21 | 8.26 |
| 4,608 | directory | 384 | 383 | 12 | 15.86 | 17.43 | 23.21 | 15.09 | 23.10 |

All native modes reported the same 2.61 MiB median process peak RSS via `getrusage`. They share fixed-capacity storage. The RSS sample does not isolate kernel watch memory. The guest index reserves 159,744 bytes for file and package keys. At 4,608 files the directory mode's initial guest build took 1,049 ms. Recovery from history loss took 840 ms and the mid-pass replacement took 903 ms. All warm arms had a median twelve VirtioFS submissions between guest begin and confirmation. The driver prints cold, recovery and overwrite results separately. Timings vary between boots and the p95 is a small-sample diagnostic.

**Decision.** Retain directory reconciliation as a descriptor-saving experiment. It cut 4,992 watches to 384 and verified a warm edit about 4.5 times faster than a full scan on the largest tree. The per-file control was still about 3.2 times faster than directory reconciliation. A directory event alone cannot authorize skipping the other 383 metadata checks. Avoid switching the general export or Wick defaults. The independent editor can still change files immediately after reconciliation, and only the controlled fixture provides an independent key for every generation.

### 6p. Measure a bounded recursive change feed and a build barrier

Compare a native macOS recursive event stream against the 6o per-file and directory controls. Determine how to establish a reliable build boundary despite event delivery delay, coalescing, lost history and writes during reconciliation. Preserve an explicit fallback when the boundary cannot be verified. Test large trees, same-name replacement, in-place edits with restored timestamps, namespace changes and cancellation during callback delivery. Report the work needed for one changed package, latency including any flush or barrier, retained resources and VM CPU while waiting. Keep asynchronous callbacks isolated from guest memory and join before releasing the export.

**Implementation and verification limits.** Run the 6o command above. The fifth arm adds one recursive file-event stream to the separate host detector. The macOS 27.2 SDK CoreServices/FSEvents.h defines the flags and FlushSync contract. The C bridge uses the selected SDK directly. A serial dispatch queue owns a 384-bit package set and sticky loss indicator. It accepts at most 256 events per callback, ignores the three fixture control files and never opens event paths. The owner stops and invalidates the stream, releases it and joins the queue before reclaiming callback state or closing the root.

Subscribe before indexing. Flush after the independent editor acknowledges completion and copy the accumulated hints on the serial queue. Rehash all twelve slots of every affected package, then flush again. Late changes, malformed paths or lost history invalidate the pass and force a new baseline, with three attempts maximum. An empty first delivery after an acknowledged edit or a failed subscription forces a complete content scan. Without a stream, the mid-pass test uses explicit writer invalidation. The driver checks the proposed IDs against the fixture oracle and requests a full recovery on a mismatch. The guest still verifies the resulting generation key. This boundary depends on quiescent writers after the final flush. It cannot provide an atomic snapshot of arbitrary host writes.

A standalone SDK probe reproduced a false return from FSEventStreamStart on this host. All sixty warm recursive edits used the scan fallback. Live delivery, flush latency and actual stream resource use remain unmeasured. Injected delivery tests cover coalescing, kernel loss and joining the serial queue during teardown. A separate maximum-index test verifies twelve hashes, zero unrelated metadata probes and one delta for a hint in package 383.

**ReleaseSafe results.** All 15 guest boots verified baseline, twenty warm edits, forced loss and mid-pass replacement. At 4,608 files, medians and nearest-rank p95 in milliseconds follow the 6o definitions. The recursive fallback retained zero source watches and peaked at 6.55 MiB process RSS. It scanned the host tree while preserving incremental guest updates.

| Policy | Watches | Hashed | Detect | Verified | P95 | Detector CPU | VM CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| vnode | 4992 | 12 | 3.87 | 4.99 | 6.36 | 3.75 | 8.36 |
| directory | 384 | 12 | 13.59 | 14.41 | 16.58 | 13.22 | 26.13 |
| scan | 0 | 4608 | 65.58 | 66.64 | 73.47 | 64.69 | 117.75 |
| recursive fallback | 0 | 4608 | 69.91 | 70.78 | 107.86 | 68.15 | 122.94 |

Keep the recursive detector experimental. Repeat on a host where the stream starts and check stream_edits, scan_edits and full_edits before attributing any speedup to FSEvents.

### 6q. Reduce guest CPU while waiting for a verified generation

Compare the current VirtioFS marker loop with bounded backoff and a host-triggered guest wakeup. Measure prompt-to-confirmation VM CPU, request counts, median and p95 across immediate, directory and scan delays. Preserve the guest key check, bound waiting and exercise notification before sleep, repeated signals, cancellation and shutdown. Keep polling as a control and avoid changing general export defaults without measurements.

**Experiment.** The original scale command still selects polling. Append `--wait` after the kernel path for nine boots on 4,608 files.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --wait
```

The fixture selects the wait policy in byte one of .step at startup. Byte zero remains the generation. Polling permits 32,768 direct reads. Backoff permits 1,024 reads with sleeps starting at 50 µs and doubling to a 1 ms cap. Wake issues one direct read. Only the scale probe with an explicit wake argument gates this read on a private pipe borrowed by the filesystem worker. After publishing .batch and writing the marker, the driver sends the generation byte. The pipe retains early notifications. The worker allows four attempts with a two-second poll per attempt, ignores duplicates of the preceding nonzero generation and rejects gaps. The ordinary VirtioFS completion wakes Linux. The guest checks the actual marker, batch generation and resulting content key.

The driver duplicates generation 21 before the mid-pass replacement test. After generation 22 the guest requests one final read and the driver closes the writer. EOF must reach the guest and the VM must report resource release. Pipe tests separately cover early delivery, timeout, ordering, duplicate exhaustion and EOF. No additional host thread or guest-memory borrower is needed. Holding the single filesystem worker prevents unrelated filesystem progress during the wait.

**Apple Silicon ReleaseSafe results.** Each row summarizes twenty warm edits. Cycle time, VM process CPU and submissions span the guest edit prompt through verified confirmation, sampled in the VMM. Wait submissions end at guest build begin and can include deferred filesystem housekeeping. CPU excludes the separate editor, detector and driver. All values are medians except nearest-rank p95. Timing units are milliseconds.

| Discovery | Wait | Cycle | P95 | VM CPU | Wait submissions | Cycle submissions |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| explicit | poll | 1.42 | 2.16 | 2.07 | 57.5 | 72.5 |
| explicit | backoff | 0.66 | 1.08 | 0.54 | 5 | 17 |
| explicit | wake | 0.75 | 1.17 | 0.52 | 3 | 14.5 |
| directory | poll | 12.57 | 14.96 | 24.14 | 1581.5 | 1591.5 |
| directory | backoff | 13.54 | 13.90 | 1.48 | 16 | 28 |
| directory | wake | 12.58 | 13.42 | 0.72 | 3 | 15 |
| scan | poll | 63.90 | 67.33 | 122.91 | 8051 | 8063 |
| scan | backoff | 60.82 | 61.80 | 3.31 | 51 | 64 |
| scan | wake | 60.31 | 61.11 | 0.77 | 3 | 15 |

**Decision.** All nine boots verified the warm edits, loss and overwrite recoveries and shutdown. Waking brought median scan-cycle VM CPU from 122.91 to 0.77 ms while keeping wait traffic at three submissions across all delays. Backoff also eliminated most polling work and left the worker free between reads. Immediate delivery favored backoff in this run. Separate boots and small samples limit latency comparisons. Preserve existing defaults and pursue an independent notification path for concurrent workloads.

### 6r. Deliver generation notifications alongside active filesystem traffic

Compare the blocking marker control and backoff with a notification path that leaves the filesystem worker available. Measure unrelated guest reads completed during host reconciliation, their tail latency, wake latency, VM CPU and submissions. Use the same generation and content checks. Exercise early and duplicate notification, cancellation, stalled readers and teardown with an outstanding wait. Keep fixture policy outside the public Wisp API.

**Experiment.** Run the six-arm fixture on the same 4,608-input tree as 6q.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --traffic
```

The notify arm borrows the existing single-port Virtio console at SPI 35 (Virtio 1.3 §5.3). After the guest opens hvc0 and sends READY, the owner can deliver one newline-terminated letter per generation, A through V, or ! for cancellation. The listener reads the same driver pipe as 6q with a 25 ms poll interval. It publishes one pending byte and interrupts the vCPU. Only the owner touches the console, interrupt level and guest buffers. The listener joins before VM teardown. The driver waits for verified confirmation before starting another generation. The console message prompts a direct marker check. The batch generation and content key remain authoritative.

Recovery exercises duplicate delivery on the pipe. The guest waits for console readiness, stalls for 10 ms and requires immediate readiness again before reading generation 21. The final cancellation prompt precedes a 10 ms delay and pipe closure. The guest must observe cancellation and power off. The two-second guest poll, existing VM alarm and driver watchdog bound failures.

Each edit starts a guest reader on the unchanged pkg2/part0. It sleeps 2 ms between attempts, validates every direct 128-byte read and stops after 48 reads or a stop request. It joins before the build. Guest timings cover the read syscall. The host timestamps each completion report at the UART using CLOCK_UPTIME_RAW, the same clock as the editor. The overlap count includes reports received from editor completion through detector reconciliation. UART overhead can undercount reads near the boundary. Pooled warm read p95 includes reads that finished after reconciliation. Wake latency spans marker publication start through the guest's validated marker report, before joining the peer. VM CPU and submissions span prompt through verified build. Logging and thread costs are included.

**Apple Silicon ReleaseSafe results.** Twenty warm edits per boot. Values are medians except nearest-rank p95. Time units are milliseconds. The Reads column gives the sample size per arm. Overlap counts reports per edit.

| Discovery | Wait | Reads | Overlap | Read p95 | Wake | Wake p95 | VM CPU | Submissions |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| directory | notify | 100 | 4 | 0.117 | 0.205 | 0.253 | 2.26 | 20 |
| directory | wake | 20 | 0 | 11.463 | 0.199 | 0.231 | 1.21 | 16 |
| directory | backoff | 106 | 5 | 0.124 | 0.799 | 1.160 | 2.28 | 34 |
| scan | notify | 496 | 24 | 0.111 | 0.175 | 0.233 | 4.73 | 39.5 |
| scan | wake | 20 | 0 | 96.387 | 0.218 | 0.233 | 1.28 | 16 |
| scan | backoff | 569 | 27.5 | 0.110 | 0.745 | 1.186 | 10.31 | 97 |

**Decision.** All six boots completed recovery, verification and shutdown. The blocking marker (`wake`) saved CPU while stalling the reader. Backoff and console notification sustained concurrent reads with similar p95 latency. Console notification cut median scan-cycle CPU and wake latency relative to backoff. Overlap counts depend on detector duration and guest scheduling. These separate boots do not establish a throughput advantage. Keep general export defaults unchanged. The fixture currently has exclusive use of the console that Wick normally owns.

### 6s. Measure generation delivery alongside Wick control traffic

Compare sharing the existing Wick session with an independent notification port under concurrent file reads and control requests. Use bounded message correlation and backpressure. Verify that a stalled reader, cancellation or reset cannot misroute a generation or delay unrelated control indefinitely. Measure control and notification p95, file progress, retained resources and VM CPU. Keep policy in the fixture or Wick and preserve the existing public Wisp API.

**Experiment.** Four boots use the 6r reader and edit sequence on 4,608 inputs.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --coexist
```

The scale guest sends a six-byte line beginning with P and a four-digit, strictly increasing request number. Wick's Session worker validates the number and returns the corresponding R line. This exercises the real worker handoff, wake and console transport with a synthetic operation. Docker HTTP handling, container execution and bulk streams are outside the timed interval. One control request and one generation may be outstanding. The guest checks both port and frame contents before accepting either. It polls for another generation for up to 2 ms after each reply before sending the next probe, with at most 128 probes per edit and a two-second reply timeout.

The shared arm multiplexes replies and generation letters on hvc0. The second arm keeps hvc0 for control and takes the inactive NIC slot for hvc1. The owner prioritizes ready control replies and retains notifications across partial TX frames. The first shared run exposed an InvalidDeferredResponse when a notification interrupted a partially received line. Both paths now wait for a frame boundary. A deferred handler accepting another request while RX credit is exhausted preserves the pending output. A device test covers that order, reset and late reply rejection. Session tests cover stale IDs and credit exhaustion.

The recovery trial holds a readable generation, sends a control probe and stalls the reader for 10 ms before consuming both. The driver repeats generation 21. Cancellation closes the notification pipe during another sequence of probes. The guest must still match its outstanding control reply and cancellation frame before powering off. The notification listener and Wick worker join before VM teardown.

**Retained resources.** Both arms use a 960-byte Session, one worker with a cancellation socket pair, one notification listener and a pipe. The smoke harness already reserves two 1,160-byte console devices. The second arm activates another pair of Virtio queues and one more guest descriptor, and occupies the NIC slot. Sizes exclude thread stacks, guest buffers and kernel allocations.

**Apple Silicon ReleaseSafe results.** Twenty warm edits per boot. Control p95 covers all warm probe round trips measured in the guest. Wake p95 includes matching any outstanding reply and validating the marker. Read p95, overlap and median VM CPU follow 6r. All times are milliseconds.

| Discovery | Port | Probes | Control p95 | Wake p95 | Read p95 | Overlap | VM CPU |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| directory | shared | 105 | 0.163 | 0.212 | 0.125 | 4 | 1.97 |
| directory | second | 106 | 0.153 | 0.182 | 0.115 | 4 | 2.02 |
| scan | shared | 514 | 0.191 | 0.305 | 0.139 | 24 | 8.42 |
| scan | second | 495 | 0.179 | 0.306 | 0.134 | 24 | 7.83 |

**Decision.** Both arms passed all four boots including recovery and cancellation. Keep the shared path for the next experiment. The second port had slightly lower control p95 in this run, but the ordering reversed for scans in the preceding run (0.103 ms shared and 0.165 ms second). Both sustained a median 24 overlapping reads during scans. There is no consistent advantage here to justify consuming the NIC slot. Keep the default Wick protocol unchanged.

### 6t. Carry verified generations through a real Wick build lifecycle

Move from numbered probes to a running Wick build fixture. Interleave verified generation changes with actual control, output and exit frames on the shared console. Check cancellation during a build, stale delivery after restart, bounded stream backpressure and clean teardown. Compare edit-to-verified-result time, control latency and VM CPU against the same workload without concurrent output. Preserve the NIC slot and the public Wisp API.

**Experiment.** Run four boots with the 4,608-input tree and the existing scale editor, detector and independent key oracle.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --lifecycle
```

The scale agent uses Wick's clone, mount namespace, chroot, privilege drop and exec path. A persistent fixture runs as UID 65534 and PID 1 in its namespace. It holds the file and package keys and opens the batch and source data through read-only /src. Its stdin receives one generation token at a time. Only the agent handles hvc0. The fixture computes the same SHA-256 index as 6o and requires the reference key before writing a success token. This measures an incremental index build, with no Docker HTTP client or compiler in the timed path.

A fixture extension to Wick v1 runs through the existing Session worker. HELLO starts run 1. After the child reads its first input it reports progress and blocks. The worker requests cancellation, the agent kills and reaps the child, and exit 137 permits run 2. A retired run-1 notification precedes the first live edit. The agent discards at most one retired notification and checks the active run, generation and direct marker. The worker rejects stale output, repeated progress and premature results. It expects exit zero after the final verified generation and responds with STOP. The driver then closes the notification pipe and requires cancellation confirmation and VM teardown.

Both arms return a generation-tagged stdout result and await a correlated acknowledgement. The output arm adds one stderr progress token per build. The child can hash while the agent forwards progress. It must receive the matching credit before publishing the result. On recovery generation 21 the child signals that hashing finished and the agent withholds credit for 10 ms, failing if stdout becomes readable. There is one outstanding exchange and a fixed 32-byte frame limit. The NIC slot remains free.

**Apple Silicon ReleaseSafe results.** Each boot runs a baseline, twenty timed edits and two recovery builds. Times in ms are medians except nearest-rank p95. Verified spans editor completion through driver receipt of the acknowledged build confirmation. Control measures the guest's stdout result round trip through the Wick worker. Wake measures marker publication through the agent's marker check. VM CPU covers prompt through confirmation and excludes the detector.

| Discovery | Output | Verified | Verified p95 | Control | Control p95 | Wake p95 | VM CPU |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| explicit | quiet | 1.208 | 1.495 | 0.031 | 0.053 | 0.192 | 1.153 |
| explicit | output | 0.834 | 1.416 | 0.040 | 0.080 | 0.160 | 0.798 |
| directory | quiet | 13.348 | 13.894 | 0.040 | 0.049 | 0.260 | 1.159 |
| directory | output | 13.255 | 13.867 | 0.030 | 0.065 | 0.244 | 1.183 |

**Decision.** All four boots verified their keys, cancellation, restart and teardown. Directory discovery took about 12 ms of the 13 ms median verified cycle. One progress record per build left control p95 at or below 0.080 ms in these runs. Separate boots and small samples do not establish a speedup from adding output. Keep the shared console experimental until larger streams and competing builds have been measured.

### 6u. Keep shared build control responsive under sustained output

Compare the single-credit lifecycle with bounded stream batches from a live build child. Exercise stdout and stderr beyond pipe capacity, a stalled consumer, cancellation before the final result and restart while old output remains queued. Require correlated results and progress for another active job. Measure edit-to-result and cancellation p95, output throughput, VM CPU, queue high-water marks and retained memory. Keep the NIC slot free and verify the same independent generation keys.

**Experiment.** Run the 4,608-file fixture with explicit edit discovery. Each invocation boots once per arm.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --sustain
```

Keep the 6t persistent index child and its independent generation keys. For each of twenty warm edits, a second Wick namespace child reads the same generation and hashes package zero. Its first stdout record carries that digest, checked by the driver against the clean reference. The child writes alternating 4 KiB stdout and stderr records tagged with the job and sequence. The agent sets each pipe to one record using Linux v6.8 F_SETPIPE_SZ. It transmits one Wick v3 data event (16 KiB) or burst event (64 KiB) per credit on hvc0, with terminal output processing disabled. Only the owner appends to the receiver. Wick's worker checks the complete event before the owner resets the slot. There is one outstanding credit in either arm.

After the first event the agent stops draining output and checks FIONREAD on both pipes. The independent index job must verify the edit while both pipes hold 4 KiB each. The agent checks occupancy again before forwarding that result. It then resumes the stream up to 64 records (128 KiB per pipe), kills and reaps the blocked producer before a final result, and requires a correlated exit-137 acknowledgement. For the first nineteen edits it starts the next producer before closing the old pipes and confirms both retired queues still hold data. The last edit releases both pipes before loss and overwrite recovery. The NIC slot stays free.

**Apple Silicon ReleaseSafe results.** Two invocations, twenty warm samples per row. Times in ms. Verified runs from editor completion through driver receipt of the persistent job's result. Kill p95 spans host dispatch of K through worker validation of the exit. CPU is median VM process CPU from edit prompt through stream teardown and replacement. Active MiB/s divides delivered payload by the sum of guest batch intervals, including initial package work and reply waits. Overall MiB/s uses complete prompt-to-stream-report cycles. Each row delivers 5 MiB.

| Run | Credit | Verified median | Verified p95 | Kill p95 | CPU | Active MiB/s | Overall MiB/s | Resident MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 16 KiB | 1.929 | 2.249 | 0.095 | 4.40 | 104.5 | 64.4 | 84.70 |
| 1 | 64 KiB | 2.035 | 2.348 | 0.091 | 4.07 | 114.4 | 69.7 | 84.64 |
| 2 | 16 KiB | 1.730 | 2.057 | 0.098 | 4.18 | 109.6 | 69.6 | 84.81 |
| 2 | 64 KiB | 2.121 | 2.372 | 0.108 | 4.23 | 113.8 | 67.4 | 84.62 |

Both arms retain a 65,608-byte host stream object and reserve a 65,552-byte guest transfer buffer. Receiver high-water marks including headers were 16,400 and 65,552 bytes. Resident MiB samples guest RAM via mincore at the twentieth retirement. It excludes host allocations and does not isolate kernel pipe memory.

**Decision.** Keep the small first credit as the latency control. The larger credit consistently improved active throughput and delayed the competing verified result. Overall throughput and CPU rankings reversed. Keep defaults unchanged. Cancellation here starts at a predetermined event boundary with the producer blocked. This does not establish latency for an independent cancellation arriving during transmission.

### 6v. Bound mid-transfer cancellation and test adaptive credits

Compare fixed-size credits with a small initial credit and larger follow-up batches when no other work is ready. Inject independent cancellations during partial records and full batches. Check that retired bytes cannot be attributed to the replacement and that the competing verified build can progress without waiting for a stalled producer. Measure cancellation from request arrival, discarded bytes, verified p95, overall throughput and VM CPU. Preserve bounded storage and single-owner guest memory access.

**Experiment.** Run three boots with the 6u explicit editor and 4,608 inputs.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --preempt
```

Fixed credits deliver 16 or 64 KiB. The adaptive fixture grants 16 KiB first, yields to the pending verified build, then grants 64 KiB while a full burst fits. Three 16 KiB credits finish the 256 KiB useful payload. The producer blocks on its input pipe after the first credit. The agent withholds release until the independent index job has verified the generation and Wick has acknowledged its result. This schedule uses a known pending job and a fixed output budget. It does not infer readiness from arbitrary application traffic.

**Cancellation protocol.** One further credit is staged for cancellation. The owner announces the first 137 payload bytes and the external driver sends a generation-tagged cancellation on the notification pipe. The driver timing includes pipe delivery. The arrival timing starts when the listener reads the tag, before interrupting the vCPU. Both end when the owner observes the worker's validated exit 137. The listener uses only atomics and the existing wake operation. The owner drains or revokes the current credit without submitting it to the worker.

On odd generations the fixture sets bit 31 of the final Wick v3 event sequence and pauses at the declared prefix. On even generations it sends the full frame without waiting. The owner keeps binary framing until the declared boundary. A still-pending cancellation after a 25 ms idle pipe poll fails the trial instead of interpreting a partial binary tail as control. This is a failure guard, not a real-time scheduling guarantee. The guest retains the old pipes across replacement. Tests cover stale IDs, revoked fragments, incorrect cancellation tags and the adaptive grant sequence.

Discarded bytes count one staged payload, including any unsent suffix, and two full 4 KiB pipes. The host copy is not counted twice. The adaptive cancellation credit is 64 KiB because the other job has already finished. Each host stream reserves 65,624 bytes. The guest reuses the existing bounded buffer. Overall throughput counts only the 256 KiB validated per edit and includes cancellation and restart time.

**Apple Silicon ReleaseSafe measurements.** Each row covers twenty warm edits, alternating paused and full transfers. Verified p95 ends at receipt of the independent build confirmation. Cancellation p95 starts at listener arrival. CPU is median VM process time per full cycle. All times are milliseconds. The in-flight column counts full transfers where the request arrived before the final byte, out of ten. The driver records the two timestamps on CLOCK_UPTIME_RAW.

| Run | Credits | Verified p95 | Cancel p95 | Discard KiB | MiB/s | CPU | In flight |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 16 KiB | 1.989 | 0.131 | 24 | 67.2 | 4.30 | 10 |
| 1 | 64 KiB | 2.200 | 0.213 | 72 | 69.5 | 4.12 | 10 |
| 1 | adaptive | 2.015 | 0.222 | 72 | 67.6 | 4.29 | 10 |
| 2 | 16 KiB | 1.898 | 0.096 | 24 | 70.2 | 4.15 | 10 |
| 2 | 64 KiB | 2.100 | 0.211 | 72 | 70.9 | 4.08 | 10 |
| 2 | adaptive | 1.910 | 0.266 | 72 | 71.8 | 4.00 | 10 |
| 3 | 16 KiB | 2.511 | 0.196 | 24 | 59.1 | 4.78 | 10 |
| 3 | 64 KiB | 2.281 | 0.230 | 72 | 67.2 | 4.20 | 10 |
| 3 | adaptive | 2.080 | 0.280 | 72 | 66.6 | 4.31 | 10 |

**Decision.** All 90 full-transfer cancellations arrived in flight. All 90 paused transfers retired without requiring the unsent suffix. The final run included the idle-poll failure guard. Adaptive credits kept verified p95 below fixed 64 KiB in each run but discarded the same 72 KiB and had higher cancellation p95. Fixed 16 KiB minimized cancellation latency and waste. No policy consistently won overall throughput. Retain the controls and existing defaults. The driver deliberately targets a final credit and the paused sender declares its boundary. These measurements do not cover arbitrary stalls at unknown byte offsets.

### 6w. Decouple cancellation granularity from stream batch size

Test independently framed fragments inside a larger output grant. Compare cancellation at arbitrary offsets with the 6v controls, including an undeclared stall, a fragmented header and stale data after restart. Require unrelated generation progress during a stall. Measure useful throughput, discarded bytes, cancellation from external request through verified exit, CPU and storage overhead. Keep ownership on the vCPU thread and preserve the NIC slot.

**Experiment.** Run the three 6v controls and the fragmented arm on the same 4,608-input fixture with explicit discovery. Each boot checks the persistent job's generation key, the competing job's package digest, cancellation, recovery and teardown.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --fragment
```

The new arm keeps the adaptive 16/64 KiB credit schedule. The guest stages one 4 KiB pipe record at a time. Each fixture frame carries a four-byte tag with job, one-based sequence and stdout/stderr identity. Zero terminates frames. Escaped data represents both zero and the escape byte. A 16-byte scan finds spans that can be copied intact. The owner validates tags and reassembles the usual v3 event for the Wick worker. No worker borrows guest memory. The agent waits for one acknowledgement per grant.

**Stall and restart checks.** The agent writes three bytes of the next header before the competing build starts. The producer remains blocked on its input pipe. The agent interrupts the prefix with a delimiter, forwards the verified result, waits for its acknowledgement and only then releases the producer. The next grant starts with a fresh header. After each replacement the agent deliberately forwards a real stderr record from the retired job. The decoder permits one such stale record before the first live grant and excludes its bytes from assembly. The driver requires 20 interrupted headers and 19 stale records per boot.

**Independent cancellation.** The host announces the first bytes of the cancellation credit. The external driver sends a tagged cancellation through the notification pipe. The guest alternates between stopping without advance notice and continuing to the end of the fragment. Paused transfers stop after 1, 2, 3, 4, 6, 9, 137, 1,023, 2,049 or 4,095 encoded bytes. The six-byte case splits an escape sequence. The owner revokes immediately, discards through a bounded delimiter and requires the matching exit frame. Tests exercise every cut of a deterministic record with and without a late suffix. A stalled sender still needs a responsive agent to kill and reap the child.

**Storage.** The host framing state adds 4,144 bytes to the 65,632-byte stream object. The fragmented guest transfer uses a 4,096-byte raw buffer and at most 8,197 bytes of encoded scratch per record. These are source-level buffer sizes, excluding thread stacks, transport and kernel storage. Discard counts one uncommitted source record and two 4 KiB pipe buffers. It excludes duplicate copies, headers and escape bytes. The receiver still reserves the full grant to hand off to Wick.

**Apple Silicon ReleaseSafe results.** Two consecutive comparisons with twenty warm edits per row. P95 times use nearest rank in ms. Cancellation starts at the external driver request and ends at verified exit. Verified p95 measures edit completion through the independent build result. Useful throughput counts 256 KiB per edit over the entire cycle, including replacement and stale replay. CPU is median VM process time per cycle in ms. Live counts requests that reached the listener before the sender's final byte reached the decoder, out of ten continuing transfers. Paused transfers are separate from that count.

| Run | Policy | Verified p95 | Cancel p95 | Discard KiB | MiB/s | CPU | Live |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | fragmented | 1.891 | 0.098 | 12 | 62.2 | 4.47 | 5 |
| 1 | small | 2.030 | 0.100 | 24 | 68.3 | 4.30 | 10 |
| 1 | large | 2.154 | 0.231 | 72 | 69.3 | 4.16 | 10 |
| 1 | adaptive | 1.863 | 0.284 | 72 | 69.8 | 4.14 | 10 |
| 2 | fragmented | 2.009 | 0.091 | 12 | 60.5 | 4.65 | 6 |
| 2 | small | 1.878 | 0.142 | 24 | 68.4 | 4.22 | 10 |
| 2 | large | 2.372 | 0.254 | 72 | 68.6 | 4.16 | 10 |
| 2 | adaptive | 1.931 | 0.238 | 72 | 68.7 | 4.21 | 10 |

**Decision.** Fragmentation cut discarded payload from 72 to 12 KiB relative to adaptive credits. External cancellation p95 stayed below 0.10 ms, with 11 of 20 continuing requests arriving in flight. The other nine arrived after buffering, so the combined p95 does not isolate mid-flight latency. Useful throughput fell about 11–12% and VM CPU rose. The fragmented arm also performs stale replay and header interruption absent from the controls. Keep this path experimental. The next comparison should hold those checks constant while reducing encoding and console writes.

### 6x. Recover throughput while retaining bounded cancellation

Compare the 6w escaped records with a path that batches writes or avoids payload scanning. Use equal stall, cancellation and stale replay schedules. Report actual console writes, wire bytes, useful throughput, VM CPU and peak storage. Separate cancellation latency for paused, in-flight and already buffered data. Require independent build progress, exact generation keys and bounded retirement with a shared console and the NIC slot free.

**Experiment.** Keep 6w's 4,608 inputs, explicit discovery, adaptive grants and escaped 4 KiB records. Change only how many whole records the guest stages for a console write. Flush before the next grant or when a worst-case record would no longer fit. The extra record offered for cancellation still uses the same ten cuts, each once paused and once continuing. The interrupted prefix, independent result, retirement and stale replay each remain separate writes.

```sh
for order in --writes --writes-reverse; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$order"
done
```

Count successful guest writes including short writes for the framed stream, from the first competing record through the final retirement. Cross-check against bytes entering the host decoder. Exclude setup, edit notifications, reverse traffic and teardown. Each boot delivered 5 MiB of useful output in 5,419,225 wire bytes with 20 interrupted headers, 19 stale replays and 12 KiB discarded per cancellation. Both jobs' keys, independent progress during stalls, restart and teardown passed on the shared console with the NIC slot free.

| Records per write limit | Writes | Decoder chunks | Peak staged B | Guest scratch B |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1,389 | 4,006 | 4,136 | 8,197 |
| 4 | 429 | 3,046 | 16,538 | 24,581 |
| 16 | 249 | 2,866 | 66,144 | 73,733 |

Scratch counts requested encoding capacity. Each arm also uses a 4,096-byte input record. Peak VM process residency ranged from 84.4 to 84.8 MiB. Host payload and header peaked at 65,552 bytes within a 65,632-byte receiver plus 4,160 bytes of framing state.

**Hardware results.** Three rounds in forward, reverse and forward order. Useful throughput includes replacement. CPU is median VM process time per edit. Latencies are p95 in ms. Cancellation starts at external request and ends at verified exit. Subgroups show p95 (sample count), which is the maximum at these sizes. Continuing requests are in flight if the listener received them before the decoder completed the record.

| Round | Limit | MiB/s | CPU ms | Verified | Cancel | Paused | In flight | Buffered |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 62.2 | 4.37 | 2.003 | 0.108 | 0.108 (10) | 0.136 (8) | 0.076 (2) |
| 1 | 4 | 69.1 | 4.06 | 1.849 | 0.086 | 0.086 (10) | 0.133 (7) | 0.061 (3) |
| 1 | 16 | 64.3 | 4.25 | 2.078 | 0.085 | 0.123 (10) | 0.069 (7) | 0.073 (3) |
| 2 | 16 | 67.9 | 4.14 | 1.922 | 0.091 | 0.126 (10) | 0.091 (7) | 0.087 (3) |
| 2 | 4 | 64.3 | 4.26 | 2.054 | 0.093 | 0.088 (10) | 0.080 (5) | 0.107 (5) |
| 2 | 1 | 62.2 | 4.49 | 2.015 | 0.093 | 0.093 (10) | 0.076 (6) | 0.147 (4) |
| 3 | 1 | 58.2 | 4.76 | 1.989 | 0.169 | 0.170 (10) | 0.094 (8) | 0.074 (2) |
| 3 | 4 | 53.0 | 5.01 | 2.762 | 0.163 | 0.163 (10) | — (0) | 0.216 (10) |
| 3 | 16 | 57.7 | 4.69 | 2.509 | 0.118 | 0.118 (10) | 0.092 (1) | 0.137 (9) |

**Decision.** Batching reduced guest writes by 69% or 82%, but decoder chunks fell only 24% or 28%. Both limits improved throughput and CPU in the first two rounds. Neither improved throughput in round three, when almost all continuing cancellations in the grouped arms arrived after buffering. Retain both as experiments. The single extra cancellation record leaves the cost of revoking a grouped write unmeasured.

### 6y. Retire a stream during an ordinary grouped write

Move cancellation into an active grant. Compare one, four and sixteen records per write with the same offered bytes and cuts inside the first, middle and last records. Exercise partial writes, blocked producers and buffered suffixes. Bound how many bytes can still arrive after revocation and prevent any from entering the replacement generation. Require unrelated build progress, exact keys, stale replay rejection and clean teardown on the shared console. Report useful throughput, CPU, peak storage, observed and worst-case discard, and request-to-exit latency by arrival state.

**Experiment.** Use 6x's 4,608 inputs and 64 useful records per edit. The next ordinary 16-record grant uses the same encoder, scratch space, pipes and write grouping. Split the guest write inside record 1, 8 or 16 at ten header and payload offsets. The split is injected at the sender, so this tests suffix handling without relying on Linux returning a short write. Each cut runs once paused and once continuing. Continuing senders finish the entire grant before reading the kill reply. Both 4 KiB pipes must be full before kill and remain full across replacement.

```sh
for order in --retire --retire-reverse; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$order"
done
```

The host opens the cancellation window when the target record reaches the decoder. For the last three continuing cases it waits for the entire grant, guaranteeing a buffered sample at each cut position. Classify by actual listener arrival. A paused sender terminates its partial frame after receiving the kill reply. The host keeps the decoder through revocation, validates successive tags and requires an empty frame before exit. No revoked record reaches the build worker. Only the expected retired stderr record can be skipped after restart.

Count whole payload records removed from the producer, including a partially transmitted record, plus both pipes. Pausing at records 1, 8 and 16 discards 12, 40 and 72 KiB respectively. Continuing always discards 72 KiB. The schedule averages 55.2 KiB. The absolute limit is 72 KiB of payload, with at most 16 × 8,197 encoded bytes in the grant. Late bytes count grant bytes entering the decoder after host revocation, excluding the empty separator and exit. The bound covers bytes, not how long a stalled peer takes to finish.

**Hardware results.** Six boots passed the independent key and digest checks, 20 interrupted headers and cancellations, 19 stale replays, recovery and teardown on the shared console with the NIC slot free. Each boot delivered 5 MiB of useful payload in 6,312,189 framed bytes. Write limits 1, 4 and 16 took 1,615, 481 and 259 successful writes and reserved 8,197, 24,581 and 73,733 encoding bytes respectively, plus one 4 KiB input record. Host peak occupancy was 65,552 bytes within the 65,632-byte receiver plus 4,192 bytes of framing state. VM process residency sampled at final retirement was 84.4–84.6 MiB.

CPU is median VM process ms per edit. Late is the maximum observed wire suffix in bytes. Latencies are p95 ms from external request through verified exit. Each subgroup shows its sample count in parentheses and p95 is the maximum for these small groups.

| Round | Limit | Useful MiB/s | CPU ms | Late B | All | Paused | In flight | Buffered |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 46.7 | 5.58 | 62,010 | 0.406 | 0.152 (10) | 0.461 (5) | 0.147 (5) |
| 1 | 4 | 55.0 | 4.85 | 66,137 | 0.371 | 0.147 (10) | 0.448 (5) | 0.145 (5) |
| 1 | 16 | 50.4 | 5.36 | 66,143 | 0.424 | 0.166 (10) | 0.479 (5) | 0.132 (5) |
| 2 | 16 | 48.7 | 5.41 | 66,143 | 0.346 | 0.172 (10) | 0.360 (6) | 0.215 (4) |
| 2 | 4 | 50.5 | 5.10 | 62,047 | 0.350 | 0.198 (10) | 0.368 (5) | 0.143 (5) |
| 2 | 1 | 43.0 | 6.05 | 59,962 | 0.445 | 0.257 (10) | 0.456 (5) | 0.143 (5) |

**Decision.** Four records per write led both rounds on useful throughput and CPU. Keep it as the experimental baseline. A smaller write alone cannot limit discard while the sender finishes every outstanding grant. In-flight cancellation was the slowest subgroup across all six boots.

### 6z. Stop producing revoked output between writes

Compare the 6y four-record baseline with a sender that checks for revocation between writes and stops reading the producer promptly. Keep the same cuts and buffered controls. Distinguish bytes already queued from additional bytes submitted after cancellation. Bound unsent staging, pipe backlog and decoder drain. Verify split replies, interrupted writes, unrelated build progress, stale replay isolation and shutdown while blocked. Measure useful throughput, CPU, discard and request-to-exit latency by arrival state before selecting a policy.

**Experiment.** Repeat 6y's four-record writes on the 4,608-input fixture. Compare finishing every grant, observing the kill reply but continuing, and stopping at the first observed kill. The latter two poll the shared console between groups during useful work too. Both read the kill reply in at least two pieces and verify the generation. All three split a write at the same ten offsets, hold the same three buffered controls and require the producer to be blocked with both pipes full at shutdown.

```sh
for order in --stop-reverse --stop; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$order"
done
```

Flush before reading the next group. The stop path consumes no further producer records after observing the reply. At a split it terminates the partial frame. Otherwise an early separator requires revocation and a complete four-record group beyond the cut. The host derives the only permitted stale stderr index from the actual retired count. Scratch stays at 24,581 encoded bytes plus one 4 KiB input record. At most four records are staged and the two pipes hold 8 KiB. Even with polling, delayed notification can cost the full 72 KiB of discarded payload. The decoder still limits a grant to 16 records of at most 8,197 wire bytes each.

**Accounting.** Late bytes enter the decoder after host revocation. Exclude the partial terminator and separator. Count bytes submitted by the guest after reading the kill reply separately. Subtracting those from late bytes gives the portion already submitted by observation, including writes in progress when the host revoked. This does not locate individual bytes in Linux or the virtqueue at the instant of revocation. Report totals over 20 edits. The unpolled arm has no intermediate observation.

**Hardware results.** Six boots passed independent generation and digest verification, 20 interrupted headers, 19 stale replays, blocked producer retirement, recovery and teardown per boot. The first round ran stop first and the second ran it last. Useful throughput includes replacement. VM CPU is median ms per edit. Discard is mean KiB including pipes. Latencies are external request through verified exit in ms, p95 with counts for each arrival state. Subgroup p95 is the maximum at these sizes.

| Round | Policy | MiB/s | CPU ms | Discard | In-flight discard | All | Paused | In flight | Buffered |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | Stop | 52.7 | 5.06 | 46.4 | 36.8 | 0.147 | 0.140 (10) | 0.154 (5) | 0.105 (5) |
| 1 | Observe | 57.2 | 4.84 | 55.2 | 72 | 0.338 | 0.116 (10) | 0.396 (5) | 0.129 (5) |
| 1 | Finish | 58.2 | 4.70 | 55.2 | 72 | 0.319 | 0.120 (10) | 0.353 (6) | 0.113 (4) |
| 2 | Finish | 58.3 | 4.65 | 55.2 | 72 | 0.325 | 0.121 (10) | 0.466 (5) | 0.076 (5) |
| 2 | Observe | 58.8 | 4.64 | 55.2 | 72 | 0.318 | 0.127 (10) | 0.321 (7) | 0.073 (3) |
| 2 | Stop | 60.2 | 4.59 | 44.8 | 37.3 | 0.137 | 0.102 (10) | 0.225 (6) | 0.073 (4) |

Paused and buffered discard averaged 38.4 and 72 KiB respectively in every arm. The observer had 59,855 and 41,334 late bytes already submitted by observation and sent another 198,432 and 214,968 bytes afterwards. Stop had 43,608 and 47,448 already submitted and sent zero additional payload bytes. It ended five continuing grants early in each boot. Maximum late suffix fell from 66,137 bytes in both unpolled runs to 16,536 and 16,535 bytes.

**Decision.** Use four-record writes with early stop for the next integration experiment. Cancellation p95 more than halved in both rounds. Throughput and CPU moved in opposite directions between rounds, so retain the unpolled comparison. The test forces split writes and reads at the application boundary. It does not establish a kernel short-write rate or a hard latency bound.

## 7. Exercise shared control with a real incremental build

Run a pinned ARM64 Linux build tool in a disposable Wick workload against an explicit host source tree. Reuse a guest-local dependency and output cache. Compare cold build, no-op, single-file edit, rename, deletion and recovery with and without a competing output-heavy job. Verify the actual build output against a clean reference, propagate failures and retire the competing job during output. Compare four-record early stop and finish on the shared console. Report edit-to-verified-output latency, VM CPU, filesystem operations, cache reuse and cancellation by arrival state. Keep the NIC slot free and distinguish fixture results from Docker client compatibility.

**Experiment.** Use the installed Go 1.27.5 toolchain on Apple Silicon. The optional driver cross-builds Go's `src/cmd/asm` for Linux ARM64 with CGO and module downloads disabled. Both host and guest check the stripped executable against SHA-256 `a65bea74daac99f7683f282b6384550bbb1c90c716b461ab00527e94375b165b`. Installation copies the tool from the disposable share to the guest ramdisk before timing. A different toolchain or binary fails the run. Routine Zig builds do not require Go.

```sh
python3 -B guest/assembly_test.py
for order in --assemble --assemble-reverse; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$order"
done
```

The unprivileged Wick fixture assembles three Go assembly files from read-only VirtioFS. One includes a required header. The guest tracks fixed dependencies by path and content in memory and keeps object files on a private 1 MiB no-exec tmpfs. Rename invalidates the affected object because it embeds source paths. Deleting the header must produce assembler exit 1, invalidate the affected cache entry and return no output digest. Restoring the header must produce a new verified object. A final generation coalesces an edit and a rename.

The host prepares independent clean objects outside timing using the native assembler targeting Linux ARM64 with paths normalized to `/src`. Each generation rereads all successful guest objects, even hits. A 35-byte child report carries generation, exit status, invocation count and SHA-256 over the three ordered object digests. The agent emits that report on the benchmark UART. The host checks all fields before accepting the shared-console lifecycle acknowledgement. Unexpected failures abort the trial. Explicit generation delivery bypasses change discovery. This measures a fixed dependency graph and real assembler subprocesses, without claiming Docker client or general Go build support.

The initial baseline runs before contention. Generation A drops both object and dependency caches and rebuilds after the competing job starts. This is an empty application cache with warm OS pages. The next 19 measured generations include three no-ops and four each of edit, rename, missing header and recovery. The competing fixture uses a separate twelve-file package, sends its initial grant, stalls through the independent build, then resumes and is cancelled during output. Quiet uses the same console without that job. The NIC slot remains free.

**Hardware results.** Six boots in two opposite orders passed all 138 generation checks, including 24 expected failures. Each boot reused 41 of 57 warm object opportunities, with 12 successful rebuilds and four failed invocations. The first uncontended baseline took 3.93–4.10 ms of guest build time. Below are host edit completion to verified result in ms, one empty-cache observation per boot and medians for each subsequent operation. Delete measures time to the verified failure.

| Round | Policy | Empty | No-op | Edit | Rename | Delete | Recover |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | Quiet | 3.91 | 0.84 | 1.74 | 1.77 | 1.65 | 1.74 |
| 1 | Finish | 5.23 | 1.96 | 2.89 | 2.82 | 2.73 | 2.85 |
| 1 | Stop | 5.25 | 1.99 | 2.97 | 2.88 | 2.79 | 2.99 |
| 2 | Stop | 5.14 | 1.90 | 2.82 | 2.80 | 2.72 | 2.82 |
| 2 | Finish | 5.23 | 1.89 | 2.88 | 2.85 | 2.75 | 2.85 |
| 2 | Quiet | 3.97 | 0.84 | 1.74 | 1.75 | 1.64 | 1.77 |

VM process CPU ms and VirtioFS submissions from edit prompt through acknowledged result, including competing work. Each cell shows CPU / requests, with medians for repeated operations.

| Round | Policy | Empty | No-op | Edit | Rename | Delete | Recover |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | Quiet | 4.24 / 57 | 0.96 / 32 | 1.97 / 38.5 | 1.98 / 38.5 | 1.82 / 34.5 | 2.02 / 44.5 |
| 1 | Finish | 6.68 / 156 | 2.99 / 131 | 3.89 / 137.5 | 3.88 / 137.5 | 3.75 / 133.5 | 3.93 / 143.5 |
| 1 | Stop | 6.67 / 156 | 2.77 / 131 | 4.07 / 137.5 | 3.96 / 137.5 | 3.78 / 133.5 | 4.13 / 143.5 |
| 2 | Stop | 6.41 / 155 | 2.79 / 132 | 3.85 / 137.5 | 3.85 / 137.5 | 3.69 / 133.5 | 3.95 / 143.5 |
| 2 | Finish | 6.63 / 156 | 2.92 / 131 | 3.98 / 137.5 | 3.89 / 137.5 | 3.74 / 133.5 | 3.89 / 143.5 |
| 2 | Quiet | 4.30 / 57 | 0.97 / 33 | 2.00 / 38 | 1.98 / 38.5 | 1.80 / 33.5 | 2.08 / 44.5 |

External cancellation through verified exit, p95 ms (sample count). Subgroups are small enough that p95 is the maximum.

| Round | Policy | All | Paused | In flight | Buffered |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | Finish | 0.343 | 0.082 (10) | 0.388 (7) | 0.114 (3) |
| 1 | Stop | 0.127 | 0.101 (10) | 0.131 (6) | 0.075 (4) |
| 2 | Stop | 0.144 | 0.150 (10) | 0.144 (6) | 0.075 (4) |
| 2 | Finish | 0.357 | 0.097 (10) | 0.368 (5) | 0.071 (5) |

**Decision.** Retain early stop for this workload. It improved cancellation p95 in both rounds and showed no consistent edit latency advantage. The competitor added roughly 99 filesystem submissions per edit. Even a quiet no-op needed 32–33 requests despite reusing all three objects. Measure the cost of revalidating known dependencies next.

### 7a. Reduce source revalidation without losing edits

Compare full content revalidation with an explicit generation-bound dependency delta on the same real assembler workload, quiet and under early-stop contention. Exercise timestamp-preserving changes, an atomic replacement, rename, header deletion, failed compilation, recovery and missing or duplicated notifications. Fall back to full verification on gaps. Require clean-reference equivalence and report source requests separately from competing work, along with CPU, cache reuse and verified latency.

**Experiment.** Use the pinned assembler, private object cache and clean reference from milestone 7. Compare full reads and explicit dependency notifications in quiet and four-record early-stop trials. The writer reports changes only after each completed edit. Generations 2 and 12 preserve size and mtime, 7 and 17 atomically replace the source, and each five-generation cycle includes a rename, missing header, failed assembly and recovery. The driver drops the dependency notification at generation 12 and repeats generation 17 at 18, when a different file changes. The independent lifecycle wake still arrives in both cases.

```sh
python3 -B guest/assembly_test.py
for order in --delta-reverse --delta; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$order"
done
```

For assembly only, the 32-byte key slot of the existing generation batch carries `D`, base generation, target generation and four dirty bits followed by zero padding. Bits 0–3 select a.s, b.s or its renamed path, c.s and value.h. A valid empty mask authorizes a no-op. Absent or malformed notices, discontinuities, explicit full requests, empty caches and a previous failed compile force all four inputs to be checked. Each build still hashes the actual objects. The child appends its applied mask to the milestone 7 report. The driver independently checks that mask, invocation count, status and digest.

**Accounting.** The first 19 warm builds after the empty-cache reset include three no-ops and four of each other operation, including injected faults. Count VirtioFS submissions from cycle start until the competitor stalls as peer requests. Count the subsequent interval through verified build acknowledgement as source requests, including the batch and assembler reads. The separate wake marker and work after acknowledgement are outside both intervals. Attribution is by phase and can include delayed filesystem cleanup. CPU covers the VM process from edit prompt to acknowledgement. Latency starts at edit completion. Later cancellation and final recovery checks remain enabled.

**Hardware results.** Three rounds in reverse, forward and reverse order. All 276 generation reports across 12 boots matched the clean oracle, including 48 expected failures. Each boot reused 41 of 57 warm object opportunities. In each delta boot the dropped edit and repeated notification both forced full reads (37 source requests quiet, 36 under contention). The table gives totals over 19 warm builds, mean verified latency and median no-op source requests.

| Round | Peer | Reads | Source | Peer requests | CPU ms | Mean ms | No-op requests |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Quiet | Full | 702 | 0 | 36.93 | 1.774 | 32 |
| 1 | Quiet | Delta | 443 | 0 | 32.43 | 1.622 | 7 |
| 1 | Stop | Full | 683 | 1900 | 77.56 | 3.085 | 30 |
| 1 | Stop | Delta | 424 | 1900 | 68.50 | 2.714 | 5 |
| 2 | Quiet | Full | 702 | 0 | 37.37 | 1.787 | 31 |
| 2 | Quiet | Delta | 442 | 0 | 31.26 | 1.565 | 6 |
| 2 | Stop | Full | 682 | 1900 | 77.32 | 3.033 | 30 |
| 2 | Stop | Delta | 424 | 1902 | 90.17 | 3.797 | 5 |
| 3 | Quiet | Full | 703 | 0 | 38.71 | 1.877 | 32 |
| 3 | Quiet | Delta | 444 | 0 | 35.59 | 1.822 | 7 |
| 3 | Stop | Full | 682 | 1900 | 78.40 | 3.087 | 30 |
| 3 | Stop | Delta | 422 | 1903 | 85.18 | 3.530 | 5 |

**Decision.** Delta validation reduced source submissions by 37–38% and improved quiet mean latency in all three rounds. Under contention, the peer accounted for about 100 submissions per generation. CPU and latency regressed in two rounds. Keep full validation as the default. The explicit writer is trusted to report every change within a valid generation. A correctly sequenced but incomplete mask can still miss edits.

### 7b. Verify dependency changes from an independent editor

Compare writer-supplied masks and full verification with native macOS observation of the same real assembly workload. Remove edit hints from the independent writer. Include a same-size timestamp-preserving overwrite, atomic save, rename, failed compile, dropped event history and an edit during reconciliation. Require a stable generation or bounded retry before publishing, rescan after gaps and verify every result against a clean build. Separate detection CPU and latency, source and peer requests, and total edit latency. Alternate policies under contention to investigate the 7a timing regressions.

**Experiment.** Use the Go 1.27.5 assembler and three-unit workload from milestone 7. Run three rotations of full reads, writer-supplied masks and native observation, both quiet and with four-record early stop. Each policy occupies each boot position once under each load. Only the supplied-mask writer reports changed files. The independent writer sends a completion timestamp so the driver knows when to reconcile. It supplies no paths or dirty bits.

```sh
python3 -B guest/assembly_test.py
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --observe
```

The host harness uses macOS kqueue vnode events at explicit build boundaries. It checks the five possible names relative to an anchored directory descriptor, refusing symlinks and nonregular files. It rearms replaced files before reading, hashes new, changed or signalled files and checks all path stamps again before draining events. A parent watch covers creation of missing files. Both names of the renamed unit map to one dependency bit. Each read is bounded at 8,193 bytes. The previous baseline survives failed passes. Instability triggers a fresh scan and three failed attempts abort publication.

Drop native history at generations 12 and 18, matching the writer control's missing and replayed notifications. Generation 21 forces guest verification. At generation 22 the driver asks the independent writer to rename the second unit after both names have already been sampled. A retry is mandatory. The writer is otherwise idle until the acknowledged result. This protocol provides a checked build boundary for the fixture, with no atomic snapshot guarantee for arbitrary concurrent editors.

**Accounting.** For each boot use the 19 warm generations from 7a. Detection wall time starts at writer completion and includes pipe delivery. CPU counts the host driver thread during reconciliation, excluding the editor and VM. Total latency runs from writer completion through the verified build acknowledgement. Source and competing requests use 7a's phase boundaries. Report per-edit mean times and per-boot request totals.

**Hardware results.** All 414 reports across 18 boots matched the clean assembler reference, including 72 expected failures. Each boot reused 41 of 57 warm object opportunities. All six native boots rescanned after both losses and retried the mid-pass rename exactly once. The table uses the median of the three per-boot measurements. The last column retains mean verified latency for each round in order.

| Load | Validation | Detect µs | Detect CPU µs | Source | Peer | VM CPU ms/edit | Verified ms, rounds 1 / 2 / 3 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| Quiet | Full | 9.1 | 1.2 | 703 | 0 | 2.09 | 1.861 / 1.927 / 1.915 |
| Quiet | Writer | 11.4 | 2.7 | 444 | 0 | 1.85 | 1.781 / 1.778 / 1.755 |
| Quiet | Native | 142.0 | 122.7 | 445 | 0 | 1.85 | 1.898 / 1.952 / 1.914 |
| Early stop | Full | 12.3 | 1.6 | 683 | 1901 | 4.45 | 3.686 / 3.283 / 3.379 |
| Early stop | Writer | 17.6 | 3.9 | 424 | 1901 | 4.07 | 3.233 / 3.135 / 3.151 |
| Early stop | Native | 171.1 | 148.6 | 421 | 1902 | 4.24 | 3.331 / 3.456 / 3.624 |

**Decision.** Native observation saved about 37–38% of source requests. The wall time of host reconciliation largely consumed the quiet build savings. With early stop, native observation beat full reads in only one round. The writer arm improved on full reads in all three contended rotations, so these runs did not reproduce the writer timing regression from 7a or establish its cause. Keep full verification as the default and retain the native observer as a correctness control.

### 7c. Reduce the cost of native source observation

Compare the checked host observer with a Zig implementation that retains file descriptors and avoids reopening unchanged paths. Keep the writer independent. Measure host opens, metadata checks, bytes hashed, detection CPU and end-to-end verified latency under the same rotated quiet and contended schedules. Preserve bounded retries and revalidation after lost history, watch replacement, missing-file creation and root replacement. Include a larger source set to quantify descriptor pressure before selecting a policy.

**Experiment.** Run the 7b schedule with full guest reads, the checked Python observer and a retained-descriptor Zig observer in the existing tree detector executable. Both observers get only the writer completion timestamp. Rotate each policy through each boot position under both loads. Use the pinned Go 1.27.5 assembler and the same object oracle.

```sh
python3 -B guest/assembly_test.py
python3 -B guest/discovery_test.py
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --retain
```

Zig uses a bounded table of 101 possible names. It checks each path relative to an anchored directory descriptor, opens and watches new inodes before releasing old descriptors, and reuses retained descriptors on same-inode edits. It hashes new, changed or signalled files. It checks all paths and root identity again, then drains file and parent events before committing the candidate. The parent covers creation of a missing file. History loss closes all watches and forces fresh reads. Three unstable attempts fail the run. No per-edit heap allocations are needed in the Zig helper.

**Accounting.** Opens count attempted source opens, including absent names. Metadata counts stat-family checks including root validation. Byte counts cover SHA-256 input. Detection wall time includes pipe delivery and helper round trips. Detection CPU combines the Python driver thread with the Zig process time inside reconciliation. It excludes the writer, VM and the helper's command read and reply formatting. End-to-end latency includes generation delivery and verified object acknowledgement.

The separate host-only pressure sweep adds 96 stable assembly sources to the original four. It runs 20 edits including two history drops, checking changed masks, equal hashing and equal peak steady watch counts. Added files are watched but never compiled. Both observers pin one file descriptor per present input. Zig uses the anchored directory itself for the parent watch, plus a kqueue and a temporary descriptor during replacement. Python duplicates its anchor for the parent. Watch counts exclude the queue and transient descriptors.

**Results.** Two complete rotations of the three-round experiment produced 36 boots and 828 verified generation reports, including 144 expected failures. Every boot reused 41 of 57 warm object opportunities. All 12 observer boots per implementation rescanned on both losses and retried the mid-pass rename exactly once. Each observer hashed 613 bytes over the 19 warm builds, with 95 opens and 261 metadata checks for Python versus 17 and 301 for Zig. Below are medians across six boots per cell. Times are per-boot means per warm edit, requests are per-boot totals.

| Load | Validation | Detection µs | Detection CPU µs | Source requests | Peer requests | Verified ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Quiet | Full | 11.7 | 1.4 | 704 | 0 | 2.035 |
| Quiet | Python | 146.2 | 127.7 | 445 | 0 | 1.943 |
| Quiet | Zig | 87.4 | 64.2 | 445 | 0 | 1.900 |
| Early stop | Full | 17.1 | 2.1 | 681 | 1902 | 3.603 |
| Early stop | Python | 186.2 | 162.0 | 423 | 1901 | 3.462 |
| Early stop | Zig | 105.3 | 80.1 | 423 | 1901 | 3.440 |

Host-only totals across 20 edits per sweep, with ranges over two sweeps.

| Files | Observer | Peak watches | Opens | Metadata | Bytes hashed | CPU ms | Wall ms |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | Python | 5 | 100 | 274 | 613 | 2.15–2.21 | 2.41–2.52 |
| 4 | Zig | 5 | 17 | 315 | 613 | 1.01–1.15 | 1.30–1.52 |
| 100 | Python | 101 | 2020 | 4306 | 62053 | 32.04–32.06 | 32.35–32.38 |
| 100 | Zig | 101 | 209 | 4539 | 62053 | 9.80–10.37 | 10.15–10.82 |

**Decision.** Use Zig as the experimental small-tree observer. Its detection CPU roughly halved while metadata checks increased. End-to-end differences were small and inconsistent across matched rotations. Both implementations retain one descriptor per file. Keep full validation as the default. These measurements combine language, process and descriptor strategy changes and cannot isolate the effect of descriptor retention alone.

### 7d. Bound descriptor pressure for larger source trees

Compare retained Zig watches with a bounded directory-based Zig observer using the same process protocol. Scale the host sweep beyond the per-file descriptor budget and include changes outside the initial hot set. Verify timestamp-preserving edits, atomic replacement, deletion and recreation, history loss and stable retries. Measure descriptor high water, opens, metadata, bytes hashed and CPU as the working set changes. Run the real assembly comparison under quiet and contended schedules before selecting a crossover.

**Experiment.** Compare two modes of the same Zig helper. Both use an anchored directory, the same input names, kqueue, the same three-attempt reconciliation and the same request/reply protocol. Directory mode watches only the parent. It checks identity, size, change time and modification time on every known path, even if the parent was quiet. It opens one changed file at a time, validates the opened descriptor, hashes the content, checks the stamp again and closes the file. A second name pass and final event drain precede publication. Losing history forces fresh reads of every present input. A replaced root aborts the run.

```sh
for order in --directory --directory-reverse; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$order"
done
```

**Host sweep.** The 7c limit was 100 present files. Raise the comparison ceiling to 1,024 plus the alternate rename path. Count observer-owned descriptors including the root, queue and transient file during replacement. Exclude standard streams. The sweep launcher sets a 32-descriptor soft limit for the directory child and allows enough descriptors for the retained control. No parent limit changes. Each 20-edit interval includes two forced history losses. After the original edit set, shift to four previously untouched names distributed from the last file back toward the first quarter of the extra sources. Each new name gets a no-op, same-size overwrite with restored mtime, atomic replacement, deletion and recreation. Require the exact change mask and equal hashing across modes. Finish each sweep with a rename during reconciliation that must trigger a retry.

Each row covers 20 edits, excluding startup. Paired counts are retained / directory. CPU is total milliseconds, with ranges across the two orders. Metadata counts stat-family calls. Hashed bytes were identical.

| Files | Working set | Peak descriptors | Opens | Metadata | Bytes hashed | Retained CPU | Directory CPU |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | Original | 7 / 3 | 17 / 18 | 315 / 316 | 613 | 0.93–1.06 | 0.82–1.10 |
| 100 | Original | 103 / 3 | 209 / 210 | 4539 / 4540 | 43621 | 9.37–9.65 | 8.63–8.93 |
| 100 | Shifted | 103 / 3 | 207 / 210 | 4537 / 4540 | 45560 | 9.26–9.87 | 8.61–8.88 |
| 256 | Original | 259 / 3 | 521 / 522 | 11403 / 11404 | 113509 | 22.30–25.12 | 21.99–22.12 |
| 256 | Shifted | 259 / 3 | 519 / 522 | 11401 / 11404 | 115448 | 22.41–24.97 | 21.91–22.25 |
| 1024 | Original | 1027 / 3 | 2057 / 2058 | 45195 / 45196 | 457573 | 93.09–116.64 | 84.74–102.89 |
| 1024 | Shifted | 1027 / 3 | 2055 / 2058 | 45193 / 45196 | 459512 | 90.54–114.36 | 85.55–102.62 |

**Hardware results.** The real four-input assembler workload ran three rotations in each order. Across 36 boots all 828 generation reports matched clean references. All observer boots detected the mid-pass rename and retried once. Each boot reused 41 of 57 warm object opportunities. As in 7c, values are medians across six boots per cell, with requests totaled over 19 warm edits and times averaged per edit.

| Load | Validation | Detect µs | Detector CPU µs | Source requests | Peer requests | Verified ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Quiet | Full | 9.6 | 1.2 | 702.5 | 0 | 1.835 |
| Quiet | Retained | 83.8 | 63.3 | 444.5 | 0 | 1.871 |
| Quiet | Directory | 81.8 | 59.8 | 444 | 0 | 1.866 |
| Early stop | Full | 15.4 | 1.8 | 681 | 1901 | 3.476 |
| Early stop | Retained | 94.0 | 70.3 | 423.5 | 1900 | 3.139 |
| Early stop | Directory | 94.5 | 70.2 | 424 | 1900.5 | 3.260 |

**Decision.** For the experimental flat tree, choose directory observation when retaining all present files plus three descriptors would exceed the observer budget. Directory mode also used less CPU in both orders from 100 files upward. The four-file results establish no reliable latency crossover, and the larger sets were host-only. Keep full guest verification as the default. Both observers still inspect every known path twice. Directory mode relies on observable stamp changes for in-place edits and the fixture's quiescent publication boundary.

### 7e. Reduce per-path metadata work

Compare the directory observer with a batched macOS directory enumeration path on the same independent edits. Validate file identity, timestamps, type and absence, bound packed record parsing and handle unrelated names. Preserve history-loss recovery, root isolation and late-edit retries. Include the shifted working set through 1,024 inputs and the real assembly rotations. Report calls, metadata bytes, CPU, descriptor use and end-to-end latency before choosing a policy.

**Experiment.** Compare the 7d directory watch with two passes of macOS `getattrlistbulk` using the same anchored descriptor, source hash checks, event drain and three-attempt retry limit. Repeat the real four-input Go assembler rotations with full guest reads as a third control. Use the pinned tool and kernel setup from milestone 7.

```sh
for order in --enumerate --enumerate-reverse; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$order"
done
```

The scanner reads through EOF in 32 KiB chunks, bounding each pass at 4,096 entries including unrelated names. It validates the packed record length, attribute masks, entry status, name reference and termination before mapping exact names to bounded slots. Monitored entries require regular files with a valid length and both timestamps. Device and inode must agree with any opened file. An absent spelling requires a negative lookup because the volume can resolve differently cased names. Unknown names consume enumeration budget but cannot supply monitored slots. Invalid records abort the trial. Duplicate entries or inconsistent snapshots force a retry. The original root identity, missing-file creation and history-loss checks remain in force.

**Accounting.** Count stat-family calls, directory rewinds and enumeration calls including EOF. Count returned metadata as successful stat structures plus packed record lengths including padding, excluding unused buffer space. Source opens, reads, event calls and descriptor closes are separate from metadata calls. Host CPU includes the helper and the driver's reconciliation work. Host sweeps run under the same 32-descriptor soft limit and compare exact masks and hashed byte totals. Each tree includes an unrelated directory, a dangling symlink and a noncanonical source name. One 100-input case adds 512 more unrelated files. The larger trees measure observation only.

**Host results.** Each row covers 20 edits with two history losses. Counts and bytes are per-path / bulk. CPU is total ms across the edits with the two orderings shown as a range. Original inputs were the hot set unless marked shifted. Both modes peaked at three descriptors in every sweep.

| Inputs | Extra unrelated | Metadata calls | Metadata bytes | Per-path CPU ms | Bulk CPU ms |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0 | 316 / 284 | 38,592 / 43,872 | 1.01–2.60 | 1.05–1.86 |
| 16 | 0 | 844 / 332 | 114,624 / 100,704 | 1.96–2.18 | 1.51–1.58 |
| 32 | 0 | 1,548 / 396 | 216,000 / 176,480 | 3.24–3.34 | 2.19–2.32 |
| 64 | 0 | 2,956 / 524 | 418,752 / 328,032 | 5.74–5.75 | 3.49–3.58 |
| 100 | 0 | 4,540 / 668 | 646,848 / 498,528 | 8.76–9.98 | 5.02–9.46 |
| 100 shifted | 0 | 4,540 / 668 | 646,848 / 498,368 | 8.77–8.87 | 4.90–9.58 |
| 100 | 512 | 4,540 / 748 | 646,848 / 2,760,288 | 8.63 | 15.22–15.92 |
| 100 shifted | 512 | 4,540 / 748 | 646,848 / 2,760,128 | 8.62–8.64 | 14.63–15.35 |
| 256 | 0 | 11,404 / 1,292 | 1,635,264 / 1,237,344 | 21.35–21.38 | 11.56–12.19 |
| 256 shifted | 0 | 11,404 / 1,292 | 1,635,264 / 1,237,184 | 21.30–22.02 | 11.74–11.79 |
| 1,024 | 0 | 45,196 / 4,484 | 6,501,312 / 4,874,592 | 84.46–85.84 | 44.97–45.40 |
| 1,024 shifted | 0 | 45,196 / 4,484 | 6,501,312 / 4,874,432 | 85.16–86.08 | 45.12–45.60 |

**Hardware results.** Three rotations in each order produced 36 boots and 828 clean-reference matches, including 144 expected failures. Each observer boot used at most three descriptors and retried the mid-pass rename once. Each boot reused 41 of 57 warm object opportunities. Over 19 warm edits, per-path observation made 302 metadata calls returning 36,864 bytes. Bulk made 272 calls returning 45,856 bytes. The table shows medians over six boots per cell, with per-boot totals for VirtioFS requests and per-edit means for time.

| Load | Validation | Detect µs | Detector CPU µs | Source requests | Peer requests | Verified ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Quiet | Full | 8.8 | 1.1 | 702 | 0 | 1.802 |
| Quiet | Per-path | 74.3 | 55.0 | 444 | 0 | 1.754 |
| Quiet | Bulk | 84.6 | 63.9 | 444 | 0 | 1.755 |
| Early stop | Full | 11.3 | 1.4 | 682 | 1900 | 3.124 |
| Early stop | Per-path | 90.1 | 66.6 | 423.5 | 1900.5 | 3.097 |
| Early stop | Bulk | 101.9 | 78.7 | 423 | 1900 | 3.163 |

**Decision.** Prefer bulk enumeration experimentally for directories mostly occupied by tracked inputs at the tested 256 and 1,024 sizes. At 1,024 it removed about 90% of metadata calls and nearly halved CPU. With 100 inputs and 512 unrelated files, bulk returned over four times as many metadata bytes and CPU rose in both orders. Retain per-path checks for small or sparsely tracked directories. The four-file build showed no verified latency benefit from enumeration. Keep full guest verification as the default. The host sweep alone cannot establish a general crossover.

### 7f. Verify enumeration gains on larger real builds

Scale the real assembler graph beyond the four-input fixture with shared includes and independently editable units. Compare per-path and bulk observation in dense and sparsely tracked directories. Verify rebuilt units and all output digests against clean builds after edits, failed assembly, recovery and reconciliation races. Separate cold compilation, warm dependency checks, metadata calls and bytes, detector and VM CPU, and verified latency under quiet and contended schedules. Bound cache space, work per generation and descriptor use.

**Experiment.** Run twice with the pinned Go 1.27.5 and milestone 7 kernel setup. Each invocation rotates the observer order once for each combination of quiet or four-record early stop and zero or 512 unrelated files. The host builds 23 independent clean references before booting the VMs.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --graph
```

The 100 inputs comprise 99 ARM64 assembly units and one header shared by eight units. The independent editor changes five different units across the schedule, preserves timestamps or atomically replaces a file, alternates a rename and removes and restores the header. Generation 22 includes another rename during observation. The two observers use the same directory watch, three-descriptor limit and retry policy as 7e.

The disposable fixture uses the existing 32-byte batch slot. A G baseline selects the larger graph. Subsequent G notices extend the 7a generation pair and group mask with 96 little-endian bits for the extra units. An extra edit also rechecks c.s because they share a group bit. The guest rescans on lost history, retries marked full, malformed notices and after failed builds. One worker runs up to 99 sequential assembler processes per generation with a private 1 MiB tmpfs cache. It rereads all surviving objects, including hits, for an ordered SHA-256 of object hashes. Each failed slot contributes 32 zero bytes to the audit digest. Failed generations cannot authorize source reuse.

**Verification.** The driver checks the exact attempted unit bitmap independently of the digest. Each 19-generation warm sequence required 72 attempts and reused 1,809 objects. Every header removal failed all eight consumers while retaining the other 91 outputs. Recovery rebuilt all eight. The two recovery probes after the warm sequence check duplicate delivery and the forced race separately.

**Hardware results.** Medians of four trials per row. Empty is verified time for the first empty-cache rebuild under the selected schedule, excluding tool installation. Calls, returned bytes, detector CPU and VM process CPU are totals for 19 warm generations. Mean is verified latency per warm generation and no-op is the within-trial median for three unchanged generations. All times are milliseconds.

| Schedule | Unrelated | Observer | Empty | Calls | Bytes | Detector CPU | VM CPU | Mean | No-op | Source requests |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| quiet | 0 | per-path | 110.12 | 4334 | 617472 | 11.12 | 194.08 | 8.6 | 2.39 | 4501 |
| quiet | 0 | bulk | 114.04 | 656 | 480544 | 7.31 | 193.84 | 8.36 | 2.22 | 4499 |
| quiet | 512 | per-path | 110.64 | 4334 | 617472 | 10.64 | 186.48 | 8.19 | 2.34 | 4497 |
| quiet | 512 | bulk | 110.03 | 732 | 2629216 | 20.44 | 188.39 | 8.8 | 3.04 | 4501.5 |
| stop4 | 0 | per-path | 111.46 | 4334 | 617472 | 11.59 | 230.54 | 9.72 | 3.89 | 4474.5 |
| stop4 | 0 | bulk | 110.59 | 656 | 480544 | 8.03 | 232.51 | 9.58 | 3.64 | 4476.5 |
| stop4 | 512 | per-path | 109.66 | 4334 | 617472 | 11.21 | 227.96 | 9.57 | 3.87 | 4474 |
| stop4 | 512 | bulk | 109.9 | 732 | 2629216 | 20.41 | 225.2 | 9.89 | 4.35 | 4472 |

**Decision.** All 736 generation reports across 32 VM boots matched the clean references and expected rebuild sets. In dense directories, enumeration removed 85% of metadata calls and reduced detector CPU by 31–34%. Median warm latency improved by less than 3%. The first quiet dense pair averaged 19.68 and 12.29 ms, well above later pairs, and the contended winner varied by order. With 512 unrelated files, bulk returned 4.26 times as many metadata bytes and increased detector CPU by 82–92%. Keep per-path checks for sparse directories and bulk as an experimental dense-directory option. Keep full guest verification as the default. This fixed graph exercises real assembly with declared dependencies and does not establish performance for arbitrary projects.

### 7g. Reduce full source reads during recovery

Measure the contribution of forced rescans to the roughly 4,500 warm source requests in 7f. Separate guest source hashing, assembler reads and object verification. Compare full rereads against a bounded recovery path that reuses demonstrably unchanged source content after an assembly failure. Preserve full fallback on lost or ambiguous history. Require identical rebuild sets and clean output digests through repeated failures, edits to unrelated units during failure, header restoration, duplicate delivery and reconciliation races. Report source requests, bytes, CPU and verified latency for quiet and contended runs with equivalent cache and descriptor budgets.

**Experiment.** Re-run the 7f schedule with phase counters, then compare recovery policies with a per-path directory observer on the same dense graph. Use the milestone 7 tool and kernel setup. Each recovery invocation runs both orders under quiet and four-record early stop.

```sh
for experiment in --graph --recovery; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$experiment"
done
```

**Ownership.** Only the disposable worker owns the source hashes and object keys. An R baseline with zero padding enables source reuse after assembler failure. Subsequent notifications use the same G validation as 7f. The worker finishes hashing every changed source before launching any assembler. It clears a stale object key before attempting the unit and restores it only on success. After auditing all surviving objects, it can advance the source generation even if some objects failed. A failed unit therefore retries on the next generation even when its inputs have no new changes. G baselines retain the original full reread after failure. Both policies keep the 1 MiB cache, sequential assembler, 99-unit bound and three observer descriptors.

**Schedule.** In the recovery comparison, generations 3 and 13 remove the shared header early. Generations 4 and 14 edit a.s while the header is still missing. Eight consumers fail again while the independent edit must compile successfully. Both restorations rebuild exactly eight consumers. Drop observer history at 15 to force a full reread even with reuse enabled. Retain the original losses at 12 and 18, duplicate wake at 21 and mid-pass rename at 22.

**Accounting.** Two acknowledged pipe boundaries separate source hashing (including the generation batch), assembly and local object verification. The vCPU samples cumulative submissions and completed successful FUSE READ payload bytes at console markers. Outstanding releases can cross a marker. Verification includes reporting and can overlap deferred filesystem work even though the object bytes come from guest tmpfs. VM CPU is process CPU, including device work. The additional barriers apply to both arms, so compare latency within this experiment.

**Original graph.** Across 16 boots of the instrumented 7f schedule, six full hashing passes (four restorations and two history losses) accounted for about 81% of warm source submissions. Median full-pass submissions totaled 3,646.5 of 4,487.5 quiet and 3,642 of 4,465 contended. Full passes read 27,455 of 28,562 hashing-phase bytes. The assembler read another 5,051 bytes and object verification audited 1,926,219 local bytes.

**Recovery results.** Four trials per row, 16 boots total. Medians of totals over 19 warm generations except verified latency, which is the median trial mean. Phase CPU and VM process CPU are milliseconds. Phase totals exclude peer preparation and medians need not add up.

| Schedule | After failure | Source requests | Hash requests | Hash bytes | Hash CPU | Assembler CPU | Verify CPU | VM CPU | Verified ms |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Quiet | Reread | 5,798 | 4,958 | 37,498 | 93.77 | 100.92 | 21.92 | 221.35 | 9.67 |
| Quiet | Reuse | 2,815 | 1,978 | 15,041 | 36.15 | 90.03 | 20.94 | 151.75 | 7.26 |
| Early stop | Reread | 5,766 | 4,941.5 | 37,498 | 86.56 | 87.57 | 19.29 | 239.44 | 9.84 |
| Early stop | Reuse | 2,794.5 | 1,966 | 15,041 | 36.64 | 92.72 | 20.13 | 197.18 | 8.83 |

Across all 368 recovery generations, the attempted unit sets and ordered audit digests matched the clean references. Both arms used 88 warm assembler attempts, read 6,097 bytes during assembly and verified 1,909,583 local object bytes. The loss at generation 15 still cost 607–609 hash-phase requests. Reuse eliminated five of eight full hashing passes, reduced warm source requests by 51–52% and reduced verified latency by 25% quiet and 10% contended.

**Decision.** Retain the source snapshot independently of object validity in the experimental recovery path. The controlled editor waits for acknowledgement before editing again. These results depend on that ordering and a complete observer delta, so keep full guest verification as the default for general workloads.

### 7h. Validate source snapshots across concurrent edits

Exercise the interval between host reconciliation and guest compilation. Inject in-place changes, atomic replacement, header deletion and restoration during hashing and assembly. Detect mixed generations before accepting results or reusing their source and object state. Bound retries, fail closed under sustained churn and verify recovery against a clean build after edits stop. Compare steady-state overhead, retry counts, source traffic, CPU and verified latency with 7g under quiet and contended schedules. Keep the protocol private to the fixture.

**Experiment.** With the milestone 7 kernel, module and Go toolchain, run the 7g recovery schedule with and without final validation in both orders. Run a separate deterministic conflict schedule with the same quiet and four-record early stop policies.

```sh
for experiment in --snapshot --concurrent; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$experiment"
done
```

**Commit rule.** The private S and T baselines enable the same 99-unit worker as R. One cooperating editor atomically replaces a one-byte version file before and after each edit. Odd means writing. Even means committed. The generation specifies its expected even version (eight times the step, no wrapping in 23 generations). The two edits coalesced at generation 22 finish at 174 and 176. In the T schedule each injected edit advances the version by two. The worker reads the version after object verification and before publishing an audit digest or advancing source history. Acceptance requires equality with the expected even version. A torn, missing or invalid version fails closed.

**Conflict handling.** A mismatch clears the source base and all object keys. Files in the private tmpfs may still contain speculative data, so the next attempt must rehash all inputs and overwrite all outputs before using them. Failed assembler slots remain unkeyed. A retry uses only a newer committed version within the same generation. At three rejected attempts the control exchange completes with an exhaustion marker and no object result. The next generation must recover cold. There is no additional cache, background worker or public protocol change.

**Fault injection.** The worker pauses midway through key preparation or immediately after the first three compile decisions. The lifecycle harness signals the independent editor and the guest waits at most 1,024 version probes for the scheduled write. The final validation runs separately. The editor overwrites a.s in place, replaces it atomically, deletes the shared header and restores it, exercising each operation in both phases. Restoring the header after c.s failed lets later consumers see different inputs within the same attempt. Generation 16 forces three consecutive changes. Generation 17 checks all 99 rebuilt units against an independent clean build. The existing duplicate wake, observer losses and reconciliation race remain active.

**Conflict results.** All four stress boots rejected 11 attempts apiece and made 10 retries. Each boot exhausted the budget once without exposing a digest and produced 22 checked reports including successful recovery. All accepted unit bitmaps, statuses and ordered digests agreed with clean builds. Each warm schedule used 934 assembler invocations in accepted attempts plus 234 in rejected attempts. The medians below include the editor barriers, probes and rejected work in traffic and CPU. Verified time averages the 18 warm generations with results. Exhaustion and the subsequent cold rebuild are separate measurements.

| Schedule | Source requests | VM CPU ms | Verified ms | Exhaustion ms | Cold recovery ms |
|---|---:|---:|---:|---:|---:|
| Quiet | 17,668.5 | 1,389.5 | 55.98 | 177.91 | 103.60 |
| Early stop | 17,728 | 1,383.9 | 54.75 | 179.25 | 86.71 |

**Steady results.** Two invocations of `--snapshot`, four trials per row. Median totals over 19 warm generations and median trial mean for verified latency. The timer starts at editor completion, excluding writer-side version publication. Both arms used 88 assembler invocations and read 15,041 hashing bytes and 6,097 assembler bytes. The last version read is charged to verification.

| Schedule | Validation | Source requests | Detector CPU ms | VM CPU ms | Verified ms |
|---|---|---:|---:|---:|---:|
| Quiet | 7g | 2,817 | 11.34 | 159.62 | 7.78 |
| Quiet | Versioned | 2,946.5 | 10.57 | 157.96 | 7.57 |
| Early stop | 7g | 2,794 | 10.40 | 188.99 | 8.39 |
| Early stop | Versioned | 2,921.5 | 11.43 | 204.03 | 9.11 |

**Decision.** Final validation added about 4.6% more source submissions. Quiet latency varied by order. Contended latency rose in all four pairs, with an 8.6% median increase. Keep this private to the controlled fixture. An arbitrary host writer can bypass the version file. This check establishes consistency only through the final version read with the cooperating writer. It provides no isolation for subsequent changes.

### 7i. Bound recompilation after a rejected snapshot

Compare 7h full invalidation with retaining previously verified objects untouched by any rejected attempt. Invalidate a key before overwriting its output. Rehash all inputs after conflicts and prove a retained key still matches before reuse. Exercise partial overwrites, failed consumers, edits reverted to original bytes, repeated conflicts and cold recovery after exhaustion. Require clean digests and exact unit sets. Measure wasted invocations, source requests, CPU and verified latency against 7h with the same retry, descriptor and cache limits.

**Experiment.** Run twice with the milestone 7 kernel, module and Go toolchain. Each invocation alternates full and selective invalidation order for quiet and four-record early stop. Both arms use the same 7h version checks, three-attempt limit, sequential assembler, 1 MiB private tmpfs and three observer descriptors.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --selective
```

**Ownership.** The U baseline selects bounded invalidation. The T control retains the 7h behavior. Before launching the assembler the worker clears the target key and marks the attempt in the existing 128-bit unit bitmap. On rejection it clears every marked key, including any successful speculative replacements. A failed or partial write cannot restore an earlier key. Clearing the source generation forces a complete rehash before retry. A retained object must still match the recomputed input path, source and declared dependency key. The worker rereads every successful output for the audit digest. Exhausting the budget clears all keys in both arms. No second object store or additional descriptors are required.

**Checks.** Both arms extend the 7h conflict schedule with two reversions. Generation 13 removes the header and restores its generation 10 bytes after c.s fails. Even though the header matches the last accepted version, all eight attempted consumers must rebuild. Generation 16 restores the original a.s on the third conflict. Its first attempt is a no-op. Selective retries must each rebuild only a.s. Neither arm can publish the exhausted generation, and both must rebuild all 99 units at 17. The driver checks the exact attempted bitmap and count on rejected attempts as well as accepted ones, the full source mask on retries and the clean reference digest on every accepted report.

**Hardware results.** Four trials per row. Medians of 19 warm generation totals, including discarded work and exhaustion. Verified latency is the median trial mean for the 18 warm generations with an accepted result. The conflict schedule includes deterministic pauses and version probes.

| Schedule | Invalidation | Accepted runs | Discarded runs | Source requests | Hash requests | Detector CPU ms | VM CPU ms | Verified ms |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Quiet | Full | 934 | 234 | 17,621 | 8,954 | 15.44 | 1,232.06 | 49.26 |
| Quiet | Selective | 198 | 38 | 11,490.5 | 8,967.5 | 15.97 | 433.62 | 17.93 |
| Early stop | Full | 934 | 234 | 17,628.5 | 8,935.5 | 16.79 | 1,329.81 | 52.13 |
| Early stop | Selective | 198 | 38 | 11,490.5 | 8,978 | 15.92 | 463.70 | 18.86 |

All 16 boots rejected 11 attempts each, exhausted once and verified 22 accepted results apiece. The median time to exhaustion fell from 155–166 ms to 19 ms. Cold recovery still took 80–81 ms with selective invalidation.

**Decision.** Prefer selective invalidation in the cooperating-editor experiment. It cut discarded invocations by 84%, source requests by 35% and mean verified latency by 64% in both schedules. Hashing still accounts for about 78% of source submissions. Keep the full fallback on exhaustion and retain the control for regression testing. The injected conflict rate does not predict normal build latency.

### 7j. Batch input reads for full retry verification

Compare the per-file retry scan with a bounded, generation-bound batch of source bytes for the same graph. Keep guest hashing of every input, the final version check and the 7i object rules. Account for host preparation, transfer bytes, guest memory and all additional copies. Exercise malformed, missing and stale batches and writes during preparation or consumption. Require identical accepted digests, retry limits and cold recovery. Measure quiet and contended end-to-end latency, CPU and requests including the cost of preparing the batch, and check the overhead on conflict-free builds.

**Experiment.** Use the 7i graph and kernel setup. Compare per-file verification with batched reads on the same reversion schedule, exercise bad frames separately and run the guarded 7g schedule without conflicts. Both orders use the same observer and the same three-attempt limit.

```sh
for experiment in --retry-batch --retry-faults --retry-idle; do
  zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
    -Dfs-module="$MODULE" -- "$IMAGE" "$experiment"
done
```

**Private fixture protocol.** B enables batched retries with selective invalidation and C enables the same read path without injected writes. The cooperating editor prepares a frame under its odd version only when a retry remains. It checks the marker before and after collecting inputs, atomically replaces .retry and commits the even version with the SHA-256 of the frame in .epoch. A single-byte commit carries no batch. The guest binds the digest from the rejecting attempt to the next full scan. It retains the final version check, recomputes all 100 source hashes and checks each object key as in 7i. The assembler still reads live files. Version changes during key preparation or compilation invalidate the attempt.

**Layout and limits.** A frame starts with ASCII B1, the even version and a one-byte b.s/moved.s selector. The 100 ordered slots are a.s, b.s or moved.s, c.s, value.h and extra0.s through extra95.s. Each has a little-endian 16-bit length followed by at most 8,192 bytes. Only value.h can be absent (length zero). The 16 KiB aggregate limit includes framing. Oversized graphs get no digest. Missing, stale, corrupt, truncated or malformed frames cannot supply keys and trigger the ordinary full scan. A bad commit record aborts the worker.

**Copy and resource accounting.** The host opens one source at a time, reads it into a bounded Python bytes object, copies each payload into one bytearray and writes the frame to a disposable file. Host preparation time includes opens, stat checks, hashing, temporary files, renames and commit publication. Each stress run publishes ten frames totaling 47,244 bytes including 2,040 framing bytes, plus 320 digest bytes across ten commits. Physical FUSE traffic also includes version polling and metadata. The guest reads through the usual VirtioFS staging and guest kernel buffers into a 16,385-byte stack buffer including an oversize sentinel. The decoder hashes slices directly, then installs a complete candidate containing 3,200 hash bytes and a spelling flag. It retains no payload between attempts. The frame checksum adds one full pass on each side. The 1 MiB object cache and three-descriptor observer bound are unchanged.

**Hardware results.** Two runs of `--retry-batch` gave four trials per row. Medians of warm totals include all 19 generations, rejected attempts and exhaustion. Verified latency is the median trial mean over 18 generations with results. The editor works inside the timed conflict window, so preparation is already included in latency. Detector CPU, editor preparation CPU and VM process CPU are separate. Times are milliseconds. Hash bytes count successful FUSE READ payloads in the hashing phase, including batch and marker reads that fall in that interval.

| Schedule | Retry path | Source requests | Hash requests | Hash bytes | Prep wall | Prep CPU | Detector CPU | VM CPU | Verified |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Quiet | Per-file | 11,485.5 | 8,953.5 | 64,724 | 0 | 0 | 15.79 | 445.10 | 18.42 |
| Quiet | Batch | 7,782.5 | 4,334.5 | 67,668.5 | 23.97 | 23.81 | 16.01 | 393.39 | 17.51 |
| Early stop | Per-file | 11,459 | 8,939 | 64,724.5 | 0 | 0 | 15.97 | 468.33 | 18.98 |
| Early stop | Batch | 7,803.5 | 4,392.5 | 65,151.5 | 23.71 | 23.60 | 15.89 | 412.77 | 17.64 |

The eight batch boots used all 80 expected frames. Four additional fault boots rejected 16 frames (missing, stale with matching checksum, truncated with matching checksum and corrupted after hashing) and used the other 24. Every stress boot had 11 rejections, ten retries, 198 accepted assembler invocations and 38 discarded invocations. All 22 accepted reports per boot matched the reference including the 99-unit recovery after exhaustion. The host-only race test changed an already copied source and advanced the marker during collection. Publication stopped. Generation 16 changed a.s while the guest was deriving keys from each of two batches. Neither speculative report was accepted.

**Conflict-free control.** A build check overlapped part of the first idle rotation, so these numbers use a separate eight-boot rotation with two trials per row. No batch was prepared or consumed. Hashing read 15,041 bytes in every trial. Quiet per-file versus batch-enabled measured 2,947 versus 2,943.5 requests, 160.54 versus 162.31 ms VM CPU and 7.67 versus 7.82 ms verified latency. Early stop measured 2,920.5 versus 2,923 requests, 203.61 versus 213.89 ms VM CPU and 9.09 versus 9.54 ms verified latency. The sample is too small to resolve the cause of those differences.

**Decision.** Batched retries cut source submissions by about 32% and median verified latency by 5% quiet and 7% contended. The contended pair with 38.57 and 33.16 ms trial means is included. Preparation spent about 24 ms of additional editor CPU per schedule. The guest still polls the marker during preparation. Keep this experimental and limited to cooperating writers. The checksum binds a frame to an editor commit but cannot detect an unrelated writer bypassing that editor.

### 7k. Measure and reduce polling during retry preparation

Separate marker probes and their payloads from source requests during the deterministic edit barriers. Compare the 7j polling control with a bounded wait that avoids repeated filesystem work during slow publication. Include immediate, delayed and abandoned edits, cancellation and teardown under contention. Preserve the final version read, fallback rules, exact rebuild sets and cold recovery. Account for CPU across editor, detector and VM, plus verified latency and tail delays. Keep harness synchronization costs separate from conclusions about normal filesystem operations.

**Experiment.** Use the milestone 7 toolchain and kernel setup. The same clean reference graph serves both wait policies, with and without extra delay, plus a parked fault arm. Run both orders under quiet and four-record early stop.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --retry-wait
```

**Wait ownership.** The 7j control probes the version file up to 1,024 times. The private W baseline probes immediately, then uses Linux poll on the existing worker input pipe with a 1 ms timeout before each subsequent probe, at most 128 probes. A miss waits for the poll timeout. The editor does not signal this pipe. The lifecycle parent is its only writer and can interrupt the wait with a cancellation byte. Unexpected input, disconnect, stale versions or skipped publications fail closed. Only the next even version releases the barrier. The assembler still performs an independent final version read before publishing any result.

**Schedules.** The normal arm starts editing immediately. The delayed arm holds the marker odd for an extra 8 ms at generations 5 and 14, once during assembly and once during hashing. A separate fault arm exercises the four 7j fallback cases. After generation 20's timed result, each parked boot waits for a publication that never comes, checks timeout, then starts a second wait and cancels it after the first miss. The competing producer remains stalled during these checks in the contended arm. Generations 21 and 22 must still complete, followed by worker reap, channel cancellation and VM resource release. The cap limits probe count. Elapsed time also depends on I/O and scheduling.

**Accounting.** Console markers bracket each of the 11 injected waits. The worker reports the exact number of version probes and blocks on its pipe until the host samples the end counters. Marker requests and bytes are VirtioFS submissions and successful READ payloads within those intervals. Asynchronous releases can cross a boundary. Remaining requests include source hashing, assembly, final version checks and reporting. Editor CPU includes timed ordinary edits and injected publication work, including batch preparation. Detector CPU includes reconciliation after conflicts. VM CPU includes all marker waits. The timeout and cancellation exercises occur outside the verified build interval.

**Hardware results.** One 20-boot rotation, two trials per row. Values are medians of warm totals across 19 generations including exhaustion. All times are milliseconds. The last two columns are medians of the maximum barrier delay and mean verified latency per trial respectively. Verified latency excludes the exhausted generation.

| Schedule | Edit | Wait | Probes | Marker requests | Marker bytes | Other requests | Marker VM CPU | Editor CPU | Detector CPU | VM CPU | Max wait | Verified |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Quiet | Immediate | Poll | 106 | 659.5 | 586 | 5,083 | 37.53 | 60.50 | 25.70 | 721.62 | 11.11 | 43.80 |
| Quiet | Immediate | Park | 37.5 | 248 | 421.5 | 5,083.5 | 22.23 | 56.94 | 27.02 | 731.93 | 6.96 | 42.76 |
| Quiet | Delayed | Poll | 161.5 | 1,000 | 609.5 | 5,097.5 | 56.02 | 55.76 | 26.14 | 763.56 | 13.91 | 44.72 |
| Quiet | Delayed | Park | 42 | 278 | 426 | 5,112.5 | 24.10 | 55.04 | 26.55 | 759.47 | 15.78 | 52.51 |
| Early stop | Immediate | Poll | 74.5 | 465.5 | 474.5 | 5,095 | 29.70 | 54.47 | 23.31 | 857.38 | 7.98 | 57.62 |
| Early stop | Immediate | Park | 37.5 | 246 | 405.5 | 5,050 | 18.69 | 60.36 | 25.18 | 785.20 | 9.74 | 48.54 |
| Early stop | Delayed | Poll | 201 | 1,235.5 | 601 | 5,049 | 58.44 | 52.71 | 23.74 | 812.67 | 15.16 | 46.21 |
| Early stop | Delayed | Park | 45.5 | 300 | 429.5 | 5,056.5 | 24.99 | 53.51 | 24.90 | 808.23 | 14.88 | 50.82 |

All 20 boots matched the 22 accepted reports, 198 accepted and 38 discarded assembler invocations, 11 conflicts, one exhaustion and cold recovery. Four fault boots took 16 full-scan fallbacks and 24 batch hits. All 12 parked boots timed out on an unpublished version in 191–268 ms, then acknowledged cancellation in 3.5–23.7 µs and completed teardown. Cancellation timing starts at the parent pipe write after the first miss.

**Decision.** Parking reduced marker submissions by 47–62% with immediate edits and 72–76% with delayed edits. Delayed marker CPU fell about 57%, but mean verified latency increased in both delayed schedules. Keep parking opt-in. These are costs of the deterministic test barriers. Other source requests barely changed. Use within-rotation comparisons because host load and build times differed substantially from 7j.

### 7l. Wake retry verification on publication

Compare explicit editor completion notification with bounded parking under the same workload. Keep wake delivery separate from the trusted final version check. Bound pending notifications, reject stale and duplicate completions, and verify timeout, cancellation, teardown and retry recovery with delayed or missing signals. Measure wake-to-verification delay, total CPU and non-marker requests. Keep the mechanism private to the fixture.

**Experiment.** Run the 7k matrix against the same 99-unit graph with bounded parking and notification, both immediate and with 8 ms of added delay on two edits. The fifth arm injects notification and batch faults. Run both orders under quiet and four-record early stop using the milestone 7 kernel and module.

```sh
zig build scale-bench -Dscale=true -Doptimize=ReleaseSafe \
  -Dfs-module="$MODULE" -- "$IMAGE" --retry-wake
```

**Ownership and ordering.** Only the private N fixture asks the lifecycle parent to await publication before releasing the worker. The driver arms one wait on the existing build pipe before requesting the edit. After the editor reports its atomic commit, the driver sends completion. A tag identifies one of three attempts within one of 20 generations. The listener owns the subscription and rejects overlapping or replayed registrations. Stale or duplicate completions consume a bounded allowance of 32 per boot. Only one outcome can enter the existing atomic mailbox. The vCPU owner alone writes a control response or changes interrupt state. The worker still requires the next committed even version and repeats the independent version check after object verification.

**Private framing.** Pipe byte 64 plus the zero-based tag arms a wait, 160 plus the tag completes it and 252 cancels the current subscription. The listener checks a 100 ms deadline at delivery and on its 25 ms idle polls. Timeout and cancellation retire the tag. On the build console the parent checks the eight-byte publication line with the current attempt encoded as ASCII ! plus the tag. Timeout (~) and cancellation (}) fall back to the same bounded marker check. No response supplies a key, digest or permission to accept an object.

**Faults.** Suppress the generation 9 completion. Cancel the second wait at 16 and replay its completion after cancellation. Surround the remaining valid completions in that arm with a stale tag and a duplicate. Require all retries, rejections and recovery to match 7i. Retain the four invalid-batch fallbacks, unpublished-version timeout, worker pipe cancellation, subsequent builds and teardown from 7k.

**Timing.** Editor completion is timestamped immediately after publication. Wake starts just before the driver writes the completion byte. Both intervals end when the vCPU owner observes the guest marker check, before compilation resumes. The host uses the macOS uptime clock for all three timestamps. The later final version check is included in end-to-end latency. Total CPU sums VM process time, driver thread time, observer work and editor work once each. Warm totals cover generations 2–20 including rejected work. Verified latency averages the 18 generations with an accepted result.

**Hardware results.** One final 20-boot rotation, two trials per row. Values are medians of trial totals or latencies in milliseconds. Editor and wake columns show trial medians through the marker check. Wake max shows the median of trial maxima. Verified is the trial mean through the accepted result. Marker CPU is part of total CPU.

| Schedule | Edit | Wait | Probes | Marker requests | Other requests | Marker CPU | Total CPU | Editor | Wake | Wake max | Verified |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Quiet | Immediate | Park | 43.5 | 289.5 | 5,120 | 27.55 | 963.94 | 1.36 | — | — | 53.81 |
| Quiet | Immediate | Notify | 11 | 77 | 5,103.5 | 10.60 | 897.22 | 0.75 | 0.69 | 1.51 | 49.05 |
| Quiet | Delayed | Park | 50.5 | 334 | 5,076 | 26.68 | 838.32 | 0.89 | — | — | 43.21 |
| Quiet | Delayed | Notify | 11 | 75.5 | 5,092 | 10.01 | 840.57 | 0.76 | 0.71 | 1.65 | 43.48 |
| Early stop | Immediate | Park | 42 | 278 | 5,087.5 | 23.21 | 1,019.08 | 1.06 | — | — | 61.05 |
| Early stop | Immediate | Notify | 11 | 75.5 | 5,063.5 | 9.29 | 936.91 | 0.67 | 0.62 | 1.71 | 53.12 |
| Early stop | Delayed | Park | 56 | 368.5 | 5,030.5 | 29.43 | 921.00 | 0.83 | — | — | 44.83 |
| Early stop | Delayed | Notify | 11 | 75 | 5,087 | 9.54 | 979.37 | 0.69 | 0.65 | 1.39 | 54.97 |

All 440 accepted reports matched clean builds. Each boot rejected 11 attempts, exhausted once and recovered cold. Each of four fault boots recovered from a missed completion and a cancelled subscription, with four invalid batch fallbacks. The missing signal raised the median worst editor-to-check delay to 101–104 ms. All workers completed the separate unpublished-marker and cancellation checks and released VM resources.

**Decision.** Notification reduced marker submissions by 73–80% with one probe per ordinary edit. Other requests barely changed. Immediate builds used less total CPU in both schedules. Delayed builds showed no consistent end-to-end benefit and the contended mean regressed. Keep this an optional harness mechanism. Two trials per row and substantial run-to-run variation limit performance conclusions.

## 8. Measure ordinary developer filesystem operations

Return to the live mount without injected edit barriers or a cooperating editor. Establish a reproducible directory traversal and Git status workload on a disposable repository. Compare native macOS, ARM64 Linux guest-local storage and the same guest using the host export. Separate cold setup from warm clean and dirty runs. Check exact tracked, untracked, modified, renamed and deleted paths after independent host edits. Record operation counts, CPU, memory, verified latency and tail variation. Keep Git and repository policy outside Wisp and identify unsupported filesystem semantics explicitly.

### 8A. Git baseline measured on Apple Silicon

Run `python3 -B guest/repository_test.py` for host checks. Hardware command:

```
zig build repository-bench -Doptimize=ReleaseSafe -Dscale=true -Dfs-module=/path/to/virtiofs.ko -- /path/to/Image /path/to/arm64-tools
```

Supply a flat directory containing Ubuntu ARM64 `git` 2.43.0, `ld-linux-aarch64.so.1`, `libc.so.6`, `libz.so.1` (1.3) and `libpcre2-8.so.0` (0.11.2). The guest checks the exact SHA-256 pins in `guest/repository.zig` before execution. These came from Colima's Ubuntu installation with Linux 6.8.0-117-generic. No downloads or binary redistribution. Native used Apple Git 2.54.0 directly. Use the two Linux arms for matched Git comparisons.

Each arm creates an independent disposable repository of 128 tracked 128-byte files in eight directories. Git 2.43 git-ls-files(1) --others with a missing alternate index enumerates all worktree files. git-status(1) porcelain v1 -z reports every untracked file. Disable optional index writes in all arms. Hash complete output against independently constructed NUL-delimited path lists, including a separate --cached check per phase. Between phases the host stages one rename with git mv, overwrites a same-size file, adds one file and deletes another. A byte outside the repo starts the dirty phase after edits finish. No invalidations, per-path hints or mid-command barriers. The RAM copy receives the changed index and equivalent edits outside timing.

One complete trial below. Times in ms include process launch and output hashing. First is separate from ten warm samples per cell. CPU is median child CPU on macOS or VM process CPU across console markers. Requests count only VirtioFS submissions. Guest setup from first marker through verified tool installation took 74.5 ms live and 316.5 ms including the RAM copy locally. Host repository creation took 135–192 ms. First use does not imply flushed OS caches.

| Storage | Phase | Command | First | Median | Max warm | CPU | Requests |
|---|---|---|---:|---:|---:|---:|---:|
| macOS | clean | walk | 13.6 | 11.0 | 14.4 | 7.2 | — |
| macOS | dirty | walk | 14.3 | 9.1 | 12.7 | 6.4 | — |
| macOS | clean | status | 12.5 | 13.9 | 16.5 | 10.4 | — |
| macOS | dirty | status | 16.4 | 13.9 | 17.7 | 10.3 | — |
| RAM | clean | walk | 6.8 | 6.6 | 8.6 | 6.5 | 0 |
| RAM | dirty | walk | 6.6 | 6.4 | 8.5 | 6.3 | 0 |
| RAM | clean | status | 7.3 | 7.7 | 10.3 | 7.5 | 0 |
| RAM | dirty | status | 9.2 | 7.4 | 9.2 | 7.2 | 0 |
| live | clean | walk | 19.3 | 20.3 | 28.1 | 19.0 | 184 |
| live | dirty | walk | 18.1 | 16.6 | 19.4 | 18.3 | 182 |
| live | clean | status | 152.7 | 131.7 | 174.4 | 124.8 | 1961.5 |
| live | dirty | status | 103.4 | 131.2 | 148.9 | 119.0 | 1971.5 |

Peak sampled resident guest RAM was 86.5 MB local and 86.0 MB live. Native children reached 6.4 MB cumulative RSS high-water, a different measure. Live clean status read only 26,973 bytes. Across three boots its warm median ranged from 85 to 132 ms with about 1,950 submissions. The host-created index contains macOS stat data and cannot refresh on the read-only export. This may amplify repeated work. No writable checkout, symlink, executable-bit, case collision, concurrent mutation, or Kiri parity claims.

## 9. Isolate Git index and worktree costs

Compare the same live tree with a guest-private index refreshed once and reused across commands. Attribute requests by operation and separate index setup from warm savings. Repeat the edit checks including same-size in-place writes and atomic replacement. Reject stale clean results. Keep Git policy in the benchmark and preserve read-only export semantics.
