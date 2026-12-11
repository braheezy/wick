# Wisp and Wick implementation plan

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

Verified two consecutive mount, lookup, open, read, close and unmount cycles in one ARM64 Linux guest. The MMIO device exposes tag `wisp`, a high-priority queue and one request queue. It serves only the immutable in-memory file `hello`. No host paths are accessible. Handling runs synchronously with bounded scratch space and no disk I/O.

Run `zig build linux-smoke -Dfs=true -Dfs-module=/path/to/virtiofs.ko -- /path/to/Image`. Omit the module for a kernel with built-in VirtioFS. Ubuntu 6.8.0-117-generic requires its matching uncompressed ARM64 module (tested SHA-256 `b08fd0a005cbe889d5c5dad82f6100c41e33a4e1638c4af902de29e82361418a`). Guest artifacts stay outside the repo.

The build translates Zig 0.17.0's bundled ARM64 Linux UAPI headers on demand. Independent tests check layout and wire bytes. See [Virtio 1.3 §5.11](https://docs.oasis-open.org/virtio/virtio/v1.3/virtio-v1.3.html), [Linux v6.8 FUSE UAPI](https://github.com/torvalds/linux/blob/v6.8/include/uapi/linux/fuse.h) and [VirtioFS driver](https://github.com/torvalds/linux/blob/v6.8/fs/fuse/virtio_fs.c).

### 5d. Export an explicit read-only host directory

Keep host filesystem work off the vCPU thread. Bound outstanding requests and inode references, enforce directory confinement during concurrent path changes, and drain pending work before releasing handles. Test missing paths, symlink escapes, host edits and atomic replacement. Measure lookup, directory scan and small read latency separately.
