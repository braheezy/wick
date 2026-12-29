# Wisp — Project Architecture

## 1. Overview

Wisp is a lightweight, high-performance virtual machine monitor (VMM) written in Zig for Apple Silicon macOS.

Unlike general-purpose virtualization software, Wisp is explicitly designed to run Linux container workloads. It leverages Apple's Hypervisor.framework directly rather than Virtualization.framework, providing control over virtual hardware, memory management, device implementations, and host–guest communication.

Wisp is intended to be independently usable as a library. Its flagship consumer will be **Wick**, a Docker-compatible container engine written in Zig.

## 2. Project goals

- Develop a competitive, minimal VMM written in Zig.
- Target Apple Silicon exclusively.
- Execute ARM64 Linux guests using hardware-assisted virtualization.
- Optimize for container workloads rather than general-purpose virtual machines.
- Minimize guest boot latency, memory consumption, VM exits, and I/O overhead.
- Maintain full control over the virtual hardware and host–guest communication.
- Favor specification-driven development and generated code wherever practical.
- Provide a stable, embeddable library interface.
- Minimize external dependencies.
- Establish measurable performance, correctness, and reliability guarantees.

Wisp is intended to be a serious systems project capable of supporting real developer workloads, not merely an educational hypervisor implementation.

## 3. Non-goals

- Intel Mac support.
- Windows or Linux hosts.
- Arbitrary guest operating systems.
- CPU instruction emulation.
- BIOS, UEFI, ACPI, or legacy hardware support.
- Graphical displays or virtual GPUs.
- General-purpose PCI device emulation.
- Implementing container orchestration or the Docker Engine API.
- Implementing a Linux-compatible kernel.

Container management belongs to Wick, not Wisp.

## 4. Architectural principles

### 4.1 Hardware specialization

Wisp should exploit its narrow target platform:

- ARM64 host and guest.
- Hardware-assisted execution through Hypervisor.framework.
- Direct Linux kernel boot.
- Device Tree-based hardware discovery.
- A controlled virtual hardware configuration.
- A known and configurable Linux kernel build.
- Virtio-MMIO as the preferred device transport.

Avoid introducing abstractions for unsupported architectures, platforms, or hardware.

### 4.2 Guest–host co-design

Wisp controls both the virtual hardware configuration and the environment in which Linux executes.

This permits optimization of:

- Guest initialization.
- Device discovery.
- Interrupt delivery.
- Memory reclamation.
- Shared-memory communication.
- Storage and networking data paths.
- Workload-aware resource allocation.

Specialization should occur primarily at the virtualization boundary. Standard Linux userspace and container-facing kernel behavior must remain intact.

### 4.3 Specification-first implementation

Existing specifications should define behavior wherever possible.

Implementation should distinguish between:

- Generated ABI definitions, constants, structures, and serialization.
- Handwritten behavioral implementations.
- Specification-derived validation.
- Conformance and differential testing.

Generated code must be reproducible, versioned, and never manually modified.

## 5. System architecture

```text
                 Wick / Other consumers
                          |
                   Wisp public API
                          |
    +-------------------------------------------+
    |                  Wisp                     |
    |                                           |
    |  VM lifecycle       Memory management     |
    |  vCPU execution     Interrupt controller  |
    |  Linux boot         Device tree builder   |
    |  Device bus         Event processing      |
    |                                           |
    |  +-------------------------------------+  |
    |  |          Virtual devices            |  |
    |  |                                     |  |
    |  | Block     Network     Filesystem    |  |
    |  | Console   Balloon     Shared Memory |  |
    |  +-------------------------------------+  |
    +-------------------------------------------+
                          |
                Hypervisor.framework
                          |
                Apple Silicon hardware
                          |
    +-------------------------------------------+
    |               Linux guest                 |
    |                                           |
    |         Guest userspace / Wick agent      |
    |                                           |
    |   Container A   Container B   Container C |
    +-------------------------------------------+
```

## 6. Core subsystems

### 6.1 Hypervisor backend

Direct integration with Apple's Hypervisor.framework using its C API.

Responsibilities:

- VM creation and destruction.
- Guest physical memory mapping.
- vCPU creation, configuration, and execution.
- ARM64 register access.
- Exception and VM exit handling.
- Interrupt injection.
- Virtual timer integration.
- Host capability detection.

Use Zig's C interoperability rather than introducing Swift or Objective-C dependencies.

### 6.2 ARM64 boot environment

Implement the Linux ARM64 boot protocol directly.

Responsibilities:

- Load an uncompressed Linux kernel image.
- Load an optional initramfs.
- Generate a Flattened Device Tree.
- Construct the guest physical address space.
- Configure initial CPU register state.
- Provide kernel command-line arguments.
- Support secondary CPU initialization through PSCI.
- Provide guest shutdown and reboot mechanisms.

No firmware or conventional bootloader is required.

### 6.3 Memory management

Provide a guest physical memory manager responsible for:

- Host-backed guest RAM.
- Address-space layout.
- Memory region registration.
- Guest-to-host address translation.
- MMIO region management.
- Safe access to guest-owned memory.
- Memory accounting.
- Dynamic memory reclamation.

Investigate:

- Lazy physical memory commitment.
- Sparse guest memory backing.
- Virtio ballooning.
- Guest-assisted page reclamation.
- Workload-aware memory allocation.
- Snapshot-compatible memory layouts.

### 6.4 Interrupts and timers

Provide the interrupt and timer infrastructure required by ARM64 Linux.

Prefer Hypervisor.framework's hardware-assisted interrupt controller facilities where available.

Responsibilities:

- GIC integration.
- Virtual CPU timer handling.
- Interrupt routing.
- Interprocessor interrupts.
- Device interrupt delivery.
- Efficient idle vCPU handling.
- Correct multicore synchronization.

### 6.5 Virtual device infrastructure

Implement a reusable virtual device subsystem.

Initial transport: Virtio-MMIO.

Responsibilities:

- MMIO register dispatch.
- Virtio feature negotiation.
- Split virtqueue implementation.
- Descriptor-chain traversal.
- Queue notification.
- Interrupt generation.
- Device lifecycle management.
- Guest memory validation.

Investigate packed virtqueues and notification suppression after establishing correctness.

Device implementations should be independent of the transport wherever practical.

## 7. Virtual devices

| Device | Purpose | Priority |
|---|---|---|
| UART console | Early kernel output and debugging | Initial |
| Virtio console | Guest communication and diagnostics | Initial |
| Virtio block | Persistent guest storage | Initial |
| Virtio entropy | Guest entropy source | Initial |
| Virtio network | Guest networking | Core |
| Virtio balloon | Memory reclamation | Core |
| Virtio socket | Standard host–guest communication | Core |
| Virtio filesystem | Host directory sharing | Core |
| Custom shared memory | Optimized host–guest IPC | Advanced |

### 7.1 Block storage

Optimize for container image layers, OverlayFS, databases, and build caches.

Initial implementation:

- Raw sparse disk images.
- Asynchronous block operations.
- Flush and durability semantics.
- Discard/TRIM support.
- Multiple outstanding requests.
- Read-only device support.

Investigate vectored I/O, copy-on-write backing, APFS cloning, and snapshot support.

### 7.2 Networking

Virtio-net supports synchronous replies and independent ingress on the VM owner. Wick's [optional libslirp backend](NETWORK.md) exercises real TCP, DNS and IPv4 egress. The worker owns sockets and exchanges copied frames with the VM owner through two bounded queues.

Compare this baseline with Apple's vmnet framework and other userspace alternatives before selecting a default. Measure packet copies, wakeups, idle CPU, throughput and tail latency alongside the cost of forwarding and isolation.

Requirements:

- Reliable outbound connectivity.
- TCP and UDP forwarding.
- IPv4 and IPv6 support.
- Configurable MAC addresses.
- Checksum and segmentation offloading where supported.
- Efficient concurrent connections.
- Minimal packet copying.

Container-level networking, DNS, IPAM, and bridge configuration remain Wick's responsibility.

### 7.3 Filesystem sharing

Make host-mounted source trees fast enough for everyday edit, build, and test loops. The target is to improve on Colima for metadata-heavy file operations while preserving the behavior developers expect from a live bind mount. Compare against recorded Colima configurations, including VZ with virtiofs. Colima exposes several mount backends with different performance characteristics. [Colima configuration](https://colima.run/docs/configuration/)

The board exposes an optional second virtio-blk device at `0x0a005000`
on interrupt 39. It has a separate FIFO worker, staging buffer and reset
barrier. Both block devices join before guest memory or borrowed files
are released. The positional file backend stages at most 8 MiB plus
request framing per worker and reports I/O errors through virtio status.
File-backed devices advertise up to 128 data segments of 64 KiB each
(Virtio 1.3 §§5.2.3–4). Without SEG_MAX, [Linux 6.12.121](https://github.com/gregkh/linux/blob/v6.12.121/drivers/block/virtio_blk.c#L1287-L1331)
falls back to a single segment. The worker validates direction, lengths
and disk bounds for every segment before transferring the contiguous
staged payload. Only the vCPU thread accesses guest pages. A failed read
publishes just the status byte.
Wick uses this slot for [managed image roots](DETACHED.md#image-base-lifetime).

Use guest-native storage by default for OCI layers, writable layers, named volumes, and build and package caches. Back it with virtual block storage so Linux handles metadata, OverlayFS, and caching locally. Keep container-to-container traffic inside the shared guest as well. Reserve host–guest file sharing for paths users explicitly export, especially source trees that need to remain editable with macOS tools.

Use VirtioFS as the first live-mount candidate. Measure the cost of lookups, directory scans, and small reads before choosing where to batch requests or cache metadata. Evaluate each caching policy with host and guest edits, atomic saves, renames, deletes, and watcher delivery. Record platform behavior for case sensitivity, symlinks, and permissions. Evaluate opt-in synchronized guest workspaces for repositories that benefit from guest-local builds, with explicit rules for conflicts and write-back.

Benchmark the same repository and tool versions on native macOS, guest-local storage, and live host mounts. Include a directory walk, Git status, a package install, and incremental rebuild after a host edit. Measure cold and warm caches separately, including change visibility and tail latency.

The [Git baseline](HISTORY.md#8a-git-baseline-measured-on-apple-silicon) found roughly 1,950 live filesystem submissions to report a clean 128-file tree. The [Wick developer probe](PROJECTS.md#releasesafe-results) measured a 35% reduction in median clean status time with a refreshed guest-local index after aligning guest wall time and exporting stable stat metadata. Preserve visibility of ordinary host edits and staged index changes before adopting this strategy.

The [guest-native workspace probe](WORKSPACES.md) checks macOS vnode events at
command boundaries and publishes a content-verified batch to a private Linux
directory. The [ext4 backend](WORKSPACES.md#persistent-disk-workspaces)
keeps a private versioned index and verifies the replica on restart.
[Small multi-file batches](WORKSPACES.md#workspace-transport) travel
with the staged manifest to avoid repeated guest opens. Keep shared
pages experimental and preserve the full recovery body on every path.
[Continuous pair sessions](WORKSPACES.md#continuous-workspaces) also use
FSEvents hints and up to 32 vnode watches for recently changed files.
Both trigger the same verified refresh while applications run. Always
reconcile read-only replicas independently at start and exec.
[Parallel directory scans](WORKSPACES.md#parallel-scans-and-session-readiness)
keep full membership checks at command boundaries. A private tmpfs
digest certifies only this service's last successful ext4 commit. Every
new service audits the persistent replica before trusting it.
[Bidirectional checkpoints](WORKSPACES.md#bidirectional-checkpoints) use
an independent ext4 tree and a host-owned common base. Reconcile only
when both services have stopped. Keep the writable guest transport
separate from the actual source directory. Warm
Git and hashing on the small tmpfs fixture closely tracked guest-local controls. Preserve
a separate opt-in contract for this approach. Ordinary live bind mounts must
continue to expose edits to already running processes.

For ordinary image sessions PID 1 mounts VirtioFS once in a private mount
namespace. Each launcher inherits the mount and clones only the authorized
project subtree into the private container root. Keep the host grant check
on every request. The [read-only cache experiment](PROJECTS.md#persistent-source-mount)
requires files to stay stable while open.

For live Wick projects, use [bounded polling after lookups](BENCHMARKS.md#live-project-worker).
Keep host I/O on the VirtioFS worker. Direct exports retain zero entry
and attribute leases. Balanced exports recheck regular file names on OPEN
and closed-file GETATTR during the two-second name lease. Measure the paired mount penalty, process CPU time and host edit
visibility together when changing this policy.

Prioritize:

- Metadata-heavy operations.
- Small-file workloads.
- File-change notification.
- Permission and ownership semantics.
- Symbolic and hard links.
- Concurrent filesystem access.
- Cache coherency.
- Safe path resolution and host filesystem isolation.

Representative workloads include Git repositories, package managers, compiler caches, and Node.js dependency trees.

### 7.4 Shared-memory communication

Milestone 5y established an optional shared-memory output path for Wick. Keep grants, completion notices and cancellation on the existing Virtio console. Put the bulk bytes in bounded, per-job guest RAM slots. This leaves the NIC slot available. The vCPU owner validates and snapshots the published slots before resuming Linux. The worker owns only host buffers. A stalled client cannot retain a pointer into guest memory.

The opt-in ring board reserves 144 KiB of no-map RAM at `0x4fddc000`. Linux v6.8 UIO exposes that one resource through `uio_pdrv_genirq` with `of_id=wick,bulk-v1` (see `drivers/uio/uio.c`, `drivers/uio/uio_pdrv_genirq.c` and `Documentation/driver-api/uio-howto.rst`). PID 1 checks the device name, address, size, zero offset and absence of a second map via a temporary read-only sysfs mount. It requires the kernel to reject an oversized mapping, closes the descriptor and marks the mapping DONTFORK. The guest no longer needs /dev/mem.

Before opening clients, Wick offers a layout CRC covering the descriptor revision and slot geometry. This detects incompatible builds. It provides no authentication. A matching capability selects the ring, explicit device absence selects coalesced console output, and malformed replies, layout mismatches or mapping errors stop startup. Reset revokes the grant and the host view. Keep the ring opt-in while measuring control latency under contention. See [mixed measurements](HISTORY.md#5z-negotiate-a-restricted-bulk-transport-and-run-mixed-workloads).

The [6b replay](HISTORY.md#6b-service-control-requests-during-a-blocked-output-grant) adds an interruptible four-slot grant (`P`). A progress header reserves a control reply without publishing data. PID 1 polls the console and the current pipe together, prioritizing control and retaining at most the remainder of one record in the granted slot. A kill retires exactly the named generation. If the producer survives, a resume command (`V`) continues that grant without new credit. Completion still requires the original sequence and validated descriptors. A paused fixture (`A`) tests cancellation of the producer itself. These are explicit replay checkpoints. Ordinary grants still wait for publication.

The [6c replay](HISTORY.md#6c-deliver-independent-cancellation-across-the-full-grant-lifetime) lets one kill cross a live four-slot grant (`L`) on the same console. PID 1 polls control and the current pipe together before every read. The console wins ties. A preemption event (kind 9) carries the victim generation, wait status in the high byte and unpublished byte count in the low 24 bits. The host uses that count only for validation and measurement. A surviving producer keeps its cursor in PID 1 and waits for `V`. If publication wins instead, the stopped owner validates and copies the grant once and accepts only an exit header over that snapshot. The worker verifies the exit before delivering surviving bytes. No additional ring slots or worker access to guest RAM are required. The silent fixture (`Z`) exercises cancellation before the first byte.

The [6d fixture](HISTORY.md#6d-drive-cancellation-from-independent-wick-clients) accepts Docker Engine v1.52 HTTP requests from another process. Wick's lifecycle worker lends the listener to one request reader while a producer holds a live grant and its peer's attach socket is full. The reader resolves the full generation, accepts at most one SIGKILL and wakes the owner. The lifecycle worker sends the wait status and acknowledges the kill after the guest confirms exit. Shutdown closes the cancellation channel before joining either worker. Only the fixture supports this schedule. General concurrent Docker API service remains open.

The [6e scheduler](HISTORY.md#6e-serve-independently-scheduled-jobs-through-a-persistent-wick-socket) keeps two jobs in one warm guest. A single worker outside the vCPU thread polls nonblocking HTTP streams and owns lifecycle state. Wick assigns the guest generation at start so creation order does not constrain execution order. Each job holds at most one undelivered batch. A full attach socket stalls credit for that job alone. The worker checks cancellation between grants and rotates among runnable jobs. Shutdown stops admission and reaps children even if neither reader drains.

The [6f mixed workload](HISTORY.md#6f-run-mixed-workloads-under-the-persistent-wick-scheduler) reserves the guest-native build volume when Wick accepts a start and holds it until PID 1 reports exit. A conflict leaves the second job available for retry. PID 1 independently checks the writer limit. Wick v3 command `W` mounts source and cache in a fresh network namespace. Only an explicit `wick-local` build on a network-enabled guest gets `X` and access to the in-process UDP peer. Neither the host export path nor the volume name crosses the console.

The [6g readiness policy](HISTORY.md#6g-recover-scheduled-throughput-while-keeping-cancellation-responsive) keeps 16 KiB grants when two jobs run. A lone producer can use the ring's four slots together. One generation owns the remaining 48 KiB of host storage until delivery or exit. A second job can start and make progress during that interval. Attach sockets request space for one framed burst. While both readers drain, Wick can skip at most three readiness scans and checks elapsed time at each publication. A partial write, detached reader, blocked peer or full burst forces a scan. These bounds apply between guest publications. They do not impose a wall-clock deadline on guest execution.

The [6h scheduler](HISTORY.md#6h-make-scheduled-cancellation-interrupt-a-stalled-guest-producer) negotiates cooperative grants with Wick v3 `Q`. PID 1 can pause a stalled transfer and return the console to Wick without publishing any slots. The host validates the generation, sequence and partial byte count before servicing clients. Only a complete publication permits a snapshot. PID 1 retains the unfinished record and the scheduler retains the original grant width. The peer can use its own slots independently. A kill takes priority over resumption and releases the slot only after guest exit. This keeps HTTP ownership on the existing worker and avoids adding a cancellation thread per job.

[Source-driven streams](HISTORY.md#6i-stream-variable-length-output-from-source-driven-jobs) use the same two slots per scheduler and four ring positions per job. Under Wick v3 cooperative negotiation, `d` grants one read and `b` grants up to four. PID 1 polls both pipes and alternates priority. Only the first read may wait. A frames event carries the starting sequence and actual slot count. The descriptor's high length bit selects stderr. The stopped VM owner validates every descriptor before copying any bytes, then Wick frames each chunk for Docker attach. A parked read releases the console. EOF follows both pipe closures and child reaping. An already exited child can retain buffered output after a rejected kill, so the guest keeps its exit code and never signals that PID again.

[Warm edits](HISTORY.md#6j-measure-and-tighten-edit-to-build-visibility-on-shared-source-trees) use zero name validity and 1 ms attribute validity in the Wick stream fixture. A fresh pathname lookup must reach the host even after READDIRPLUS. The 1 ms name trial returned stale first observations on 75 of 120 edits. Keep direct reads and content-based build keys. Open descriptors may still identify a replaced inode, and attribute caching can affect descriptor metadata. The general export defaults to zero for both TTLs. Wick v3 command `j` runs the bounded edit probe with the same mount plan, writer exclusion and stream grants as `build`.

[Fresh path lookups](HISTORY.md#6k-reduce-the-cost-of-fresh-path-lookups) keep the root-relative confined open and identity check. With zero name validity, the Wick stream fixture uses plain READDIR to avoid speculative opens and their FORGET traffic. A lookup starts a bounded worker polling window for the following file operations. The vCPU still owns queue publication. General exports stay parked. Retain the parked control for CPU-sensitive workloads and compare intermittent builds before expanding the policy.

[Intermittent builds](HISTORY.md#6l-compare-realistic-edit-and-build-cycles-against-a-guest-local-tree) favor bounded polling after every request for the measured Wick configuration. On two six-round runs this reduced p95 relative to parking and lookup bursts at the cost of higher active CPU than parking. A one-file change still read all 104 inputs and took roughly 22 times as long as a guest-local rebuild on the synthetic leaf workload. The next experiment should reduce crossings per edit while retaining a verified fallback for missed changes.

[Journal-driven builds](HISTORY.md#6m-avoid-full-source-rereads-for-a-single-edit) prototype a guest-local mirror for repeated builds on a fixed tree. A cooperating host writer reports complete generations. The guest copies changed inputs, checks the generation again, then updates the dependency graph. Gaps, overflow, directory changes or concurrent publication force a full scan. With continuous polling a 128-byte leaf edit transferred 180 bytes including journal records and took 0.47 ms versus 10.92 ms for a direct full scan. Initial staging took 11.25 ms. The experiment combines fewer crossings with skipping clean packages. It leaves regular bind mounts unchanged. Independent host writers still need a measured change-discovery mechanism with a reliable reconciliation boundary.

[Independent edits](HISTORY.md#6n-validate-host-change-discovery-with-independent-writers) use a separate editor process with no journal access required. The macOS benchmark reconciles pending vnode events at a quiescent build boundary. For a same-size edit with restored timestamps, median editor completion to verified build was 1.47 ms with kqueue and 3.46 ms with a complete content scan. The explicit change-list control took 0.87 ms. Retaining 112 watches for 104 inputs and checking every stamp limits scalability. Keep this experiment separate from general bind mounts until larger trees and concurrent writers have a measured recovery path.

[Native discovery at scale](HISTORY.md#6o-scale-change-discovery-beyond-one-descriptor-per-input) uses kqueue directory notifications and batched metadata reads for otherwise invisible in-place edits. At 4,608 inputs it retained 384 watches and verified an incremental index in 17.43 ms median. A full scan took 79.17 ms. Per-file subscriptions reached 5.49 ms with 4,992 watches. All three detectors run in Zig. The remaining work grows with tree size even for one change. The [recursive feed experiment](HISTORY.md#6p-measure-a-bounded-recursive-change-feed-and-a-build-barrier) adds two synchronous flushes around reconciliation. Stream startup failed on the test host, so live performance remains open. The verified fallback scanned all 4,608 inputs and consumed 122.94 ms of VM process CPU per median cycle while the guest update itself used 0.57 ms. In the [generation wait comparison](HISTORY.md#6q-reduce-guest-cpu-while-waiting-for-a-verified-generation), full-scan cycles used 122.91 ms median VM CPU with polling, 3.31 ms with bounded backoff and 0.77 ms with a host-triggered read completion. That read occupies the filesystem worker. The [concurrent read experiment](HISTORY.md#6r-deliver-generation-notifications-alongside-active-filesystem-traffic) found a 96.387 ms peer read p95 during full scans with that blocking marker. Console notification kept p95 at 0.111 ms and woke the guest in 0.175 ms median. Backoff achieved similar read latency but used 10.31 ms median VM CPU per cycle versus 4.73 ms for notification. The [Wick session comparison](HISTORY.md#6s-measure-generation-delivery-alongside-wick-control-traffic) measured numbered probes on the same worker alongside generation notifications. Shared and separate ports both sustained 24 median overlapping reads during full scans. Their latency ordering varied across runs. Retain the shared console for lifecycle testing to keep the NIC slot free. That comparison used synthetic control operations. The [Wick build lifecycle](HISTORY.md#6t-carry-verified-generations-through-a-real-wick-build-lifecycle) now runs the verified index in a persistent, unprivileged child with a read-only source mount. With directory discovery, median verified latency was 13.35 ms without progress output and 13.26 ms with one progress record per edit. In the [sustained output experiment](HISTORY.md#6u-keep-shared-build-control-responsive-under-sustained-output), a competing index job verified edits while both producer pipes were full. A 64 KiB credit improved active transfer throughput over 16 KiB, but delayed the competing result in both runs. Overall throughput varied. The [adaptive credit experiment](HISTORY.md#6v-bound-mid-transfer-cancellation-and-test-adaptive-credits) kept verified p95 below fixed 64 KiB in three runs. Cancellation still discarded 72 KiB with a large outstanding grant versus 24 KiB with fixed 16 KiB. [Independently framed records](HISTORY.md#6w-decouple-cancellation-granularity-from-stream-batch-size) reduced discarded payload to 12 KiB and external cancellation p95 to 0.091–0.098 ms in two runs. Useful throughput fell about 11–12% from the adaptive control. [Batching console writes](HISTORY.md#6x-recover-throughput-while-retaining-bounded-cancellation) cut writes from 1,389 to 429 with four records or 249 with sixteen. Both improved useful throughput in two of three rounds. Cancellation still targeted a separate record. [Cancellation inside a grouped grant](HISTORY.md#6y-retire-a-stream-during-an-ordinary-grouped-write) exposed up to 72 KiB of discarded payload including both pipes. Four records per write led two rounds on throughput and CPU. [Checking for revocation between writes](HISTORY.md#6z-stop-producing-revoked-output-between-writes) cut cancellation p95 from 0.319–0.325 ms to 0.137–0.147 ms in two rounds. In-flight discard averaged 36.8–37.3 KiB with early stop, though a buffered grant still costs 72 KiB. Throughput gains were inconsistent.

[Incremental ARM64 assembly](HISTORY.md#7-exercise-shared-control-with-a-real-incremental-build) verified guest-local objects against independent clean builds. Four-record early stop retained the cancellation benefit under contention (0.127–0.144 ms p95 versus 0.343–0.357 ms). Quiet no-ops still cost 32–33 VirtioFS submissions despite full object reuse. [Generation-bound dependency notifications](HISTORY.md#7a-reduce-source-revalidation-without-losing-edits) reduced build-phase submissions by 37–38% with a full rescan after gaps or failures. Quiet mean latency improved in three rounds. Under contention latency regressed in two rounds. [Independent macOS vnode observation](HISTORY.md#7b-verify-dependency-changes-from-an-independent-editor) matched the clean assembler reference through history loss and a mid-pass rename. Median host detection time was 142 µs quiet and 171 µs under contention. Source submissions fell 37–38%, with no consistent end-to-end gain. [Retaining source descriptors in Zig](HISTORY.md#7c-reduce-the-cost-of-native-source-observation) cut detection CPU roughly in half relative to the Python observer. The 100-file host sweep still needed 101 watches. [Directory-only observation](HISTORY.md#7d-bound-descriptor-pressure-for-larger-source-trees) peaked at three observer descriptors through 1,024 files, where retained watches peaked at 1,027. Use directory observation experimentally when per-file watches exceed the budget. [Batched directory enumeration](HISTORY.md#7e-reduce-per-path-metadata-work) cut host metadata calls from 45,196 to 4,484 over 20 edits at 1,024 tracked files and nearly halved CPU. It cost more CPU with 100 inputs among 512 unrelated files. The VM measurements above use three assembly units in a disposable Wick fixture and exclude tool installation.

[Scaling to 99 assembly units](HISTORY.md#7f-verify-enumeration-gains-on-larger-real-builds) verified exact rebuild sets and object digests across 32 boots. Bulk enumeration reduced detector CPU by 31–34% in dense directories, with less than 3% improvement in median warm build latency. With 512 unrelated files it increased detector CPU by 82–92%. Prefer per-path observation for small or sparsely tracked directories. Keep bulk experimental for dense directories and full guest verification as the default.

[Recovery after assembly failure](HISTORY.md#7g-reduce-full-source-reads-during-recovery) separated source snapshots from object validity. Six full hashing passes accounted for 81% of warm source submissions in the 99-unit graph. With repeated failures and unrelated edits, keeping verified source hashes across assembler errors cut warm source submissions by 51–52% and verified latency by 25% quiet and 10% contended. Lost history still forces a full reread. The 7g fixture serializes edits with build acknowledgements.

[Concurrent edit validation](HISTORY.md#7h-validate-source-snapshots-across-concurrent-edits) used a cooperating editor and a final version check. Four stress boots rejected all 44 injected conflicts, withheld results at the retry limit and recovered against clean builds. Without conflicts, validation added about 4.6% more filesystem requests and increased contended latency by 8.6%. Keep the experiment private. Ordinary host writers can bypass the version file.

[Selective retry invalidation](HISTORY.md#7i-bound-recompilation-after-a-rejected-snapshot) retains only untouched objects whose keys still match after a complete source rehash. In the controlled conflict schedule, discarded assembler invocations fell from 234 to 38 and mean verified latency fell by 64%. Exhaustion still forces a cold rebuild. Hashing accounts for about 78% of remaining source submissions.

[Batched retry reads](HISTORY.md#7j-batch-input-reads-for-full-retry-verification) reduced source submissions by 32% on the same conflict schedule. Verified latency fell by 5% quiet and 7% contended including about 24 ms of host preparation per schedule. All 16 invalid or missing batches fell back to full scans. The experiment depends on the cooperating editor and showed no conflict-free gain.

[Bounded editor waits](HISTORY.md#7k-measure-and-reduce-polling-during-retry-preparation) cut marker submissions by 72–76% during delayed edits, with roughly 57% less VM CPU in those waits. Verified latency increased under both delayed schedules. Keep parking experimental. These probes synchronize injected edits in the test harness. The remaining filesystem traffic barely changed.

[Publication notifications](HISTORY.md#7l-wake-retry-verification-on-publication) reduced marker submissions by 73–80% in the fixture while retaining independent version checks. Ordinary notifications needed one probe each. Delayed builds showed no consistent latency gain. Keep the wake path experimental and measure ordinary live-mount operations separately from synchronization in the test harness.

Potential design:

- Host-backed memory regions exposed to the guest.
- Shared command and response rings.
- Separate event notification rings.
- Dedicated bulk data buffers.
- Batched notifications.
- Explicit ownership and memory-ordering rules.

The objective is to reduce copies, context switches, and virtualization exits.

This mechanism must remain optional. Standard communication mechanisms should be available to guests that do not include a Wisp-specific driver.

## 8. Specifications and code generation

| Source | Implementation use |
|---|---|
| Apple Hypervisor.framework SDK headers | Zig bindings through C interoperability |
| ARM64 architecture specification | Register definitions, exception decoding, CPU state |
| Linux ARM64 boot protocol | Boot configuration and validation |
| PSCI specification | CPU lifecycle interface |
| ARM GIC specification | Interrupt controller semantics |
| Devicetree specification | FDT structures, serialization, hardware descriptions |
| Linux Devicetree bindings | Device compatibility and configuration validation |
| OASIS Virtio specification | Device IDs, registers, features, queues, request structures |
| Linux UAPI headers | Guest-side ABI definitions |
| FUSE UAPI headers | VirtioFS protocol structures |
| Wisp protocol schema | Custom IPC structures, serialization, validation |

Where specifications are available only as prose, maintain curated machine-readable definitions referencing the relevant specification sections.

Do not attempt to generate complex device behavior directly from prose specifications.

### 8.1 Generated code

Potential generated artifacts include:

- Register identifiers and bitfields.
- Virtio device and feature identifiers.
- MMIO register layouts.
- Device request and response structures.
- ARM64 exception syndrome decoders.
- Device Tree binding definitions.
- Protocol message types.
- ABI layout assertions.
- Serialization and deserialization routines.

### 8.2 Generation requirements

- Pin upstream specification and header versions.
- Maintain provenance for every generated definition.
- Make regeneration deterministic.
- Verify structure sizes, alignments, and offsets.
- Validate endianness explicitly.
- Integrate generation and validation into `zig build`.
- Prefer official machine-readable sources over manually transcribed definitions.
- Keep generation tools written in Zig where practical.

## 9. Public library interface

Wisp should expose a small, explicit, allocator-aware Zig API.

Conceptual interface:

```zig
var vm = try wisp.Vm.init(allocator, .{
    .memory = 512 * 1024 * 1024,
    .vcpus = 4,
    .kernel = kernel_image,
    .initramfs = initramfs_image,
    .cmdline = "console=hvc0",
});
defer vm.deinit();

try vm.addBlockDevice(.{
    .path = "data.img",
});

try vm.addNetworkDevice(.{});
try vm.addConsoleDevice(.{});

try vm.start();
try vm.wait();
```

This is illustrative rather than a finalized API.

The public interface should support:

- Explicit resource ownership.
- Configurable VM construction.
- Device registration.
- VM lifecycle control.
- Event subscription.
- Resource statistics.
- Memory and CPU configuration.
- Controlled extension through custom devices.

A C-compatible ABI may be introduced later if external consumers justify it.

## 10. Repository structure

Wick and Wisp share one Zig package. [build.zig.zon](../build.zig.zon)
names the package `wick`, pins dependencies and lists packaged paths.
[build.zig](../build.zig) exports [Wisp](../src/wisp/root.zig) as the
`wisp` module. The Wick engine, builder and [embedding example](EMBED.md)
import it with `@import("wisp")`. Wisp has no dependency on Wick.

```text
wick/
├── build.zig
├── build.zig.zon
├── src/
│   ├── wick/
│   │   ├── client.zig          CLI
│   │   ├── server.zig          Docker API
│   │   ├── builder.zig         Builder VM
│   │   ├── host/               VM launcher and host integrations
│   │   ├── guest/              Container runtime
│   │   └── harness/            Compatibility tests and benchmarks
│   └── wisp/
│       ├── root.zig            Public module
│       ├── diagnostic.zig      wisp-diagnostic CLI
│       ├── hvf/                Apple Hypervisor.framework backend
│       └── virtio/             Devices and transport
├── guest/                      Shared Linux kernel build and guest probes
├── examples/                   Wisp embedding example
├── tests/fixtures/             Guest test inputs
└── agents/                     Design notes and development guides
```

See [Wick layout and checks](QUALITY.md) for the subsystem list and rules
for adding a module root.

## 11. Performance strategy

The [same-Mac comparison](BENCHMARKS.md) identified synchronous image preparation as the largest warm launch cost. Sustained sessions now share verified archives and extracted guest bases by manifest digest. The pool dispatches up to eight concurrent cold preparations and shares work for matching digests. See [image base lifetime](DETACHED.md#image-base-lifetime) for ownership. Measure cold misses separately from repeated starts and track the first write to existing layer files. The current bases occupy guest memory and are a bounded experiment ahead of guest-native persistent image storage.

Aim to match or beat Kiri on most comparable developer operations, with host-mounted file operations also measured against Colima. Kiri's lean guest and runtime are the starting reference. Wisp's hypothesis is that direct Hypervisor.framework integration, direct Linux boot, and a narrow device model can remove measurable setup and I/O overhead. Account for the work each layer performs before removing it. [Kiri architecture](https://github.com/libracoder/kiri/blob/main/docs/development.md), [Kiri benchmark suite](https://github.com/libracoder/kiri-bench)

Define a reference workload set before comparing results. Include cold boot to agent ready, warm create/run/remove, idle resource use, block and network I/O, and both guest-local and host-mounted developer workflows. Pin both runtimes and record the Mac, guest configuration, image, cache state, and networking mode. Compare API timings and stock Docker CLI timings separately. Record medians and tail latencies, and report missing capabilities alongside the results.

Keep blocking host I/O off the vCPU path. Start with the fewest queues and workers that support the workload, with explicit buffer ownership and support for multiple outstanding requests at the device boundary. For changes to hot paths, record the expected work per request, including copies, allocations, lock acquisitions, VM exits, and wakeups where relevant. Add counters or workload measurements as those paths land. Use Hyperfine for repeatable command timings once the diagnostic can boot Linux.

Wisp should optimize measurable bottlenecks rather than assume that a lower-level virtualization API or Zig automatically provides better performance.

Focus areas:

- Direct kernel boot.
- Minimal virtual hardware initialization.
- Reduced VM exit frequency.
- Batched device notifications.
- Efficient interrupt delivery.
- Concurrent virtual device processing.
- Allocation-free hot paths where practical.
- Zero-copy or reduced-copy I/O where safe.
- Efficient guest memory reclamation.
- Low idle CPU consumption.

Measure independently:

- VM creation latency.
- Kernel boot latency.
- Time until guest userspace readiness.
- VM shutdown latency.
- VM exits per operation.
- Interrupts per operation.
- Host–guest communication latency.
- Block I/O throughput and latency.
- Network throughput and latency.
- Shared filesystem metadata performance.
- Idle and active memory consumption.
- Performance under concurrent workloads.

Compare against Virtualization.framework-based implementations and libkrun/krunkit under equivalent configurations.

Kiri reports a 112 ms median from VM creation to agent readiness. Reproduce the comparable path on the reference Mac and time VM setup, kernel boot, and agent startup separately. [Kiri benchmark breakdown](https://docs.runkiri.com/benchmarks/)

### Direct placement probe

The serial Wisp probe supports [direct placement](BENCHMARKS.md#direct-placement-into-guest-pages)
for eligible reads on live read-only and writable project mounts.
This changes only where the host writes the payload. Live handles keep
their existing visibility rules. Managed Wick uses host staging with
the [balanced cache](#balanced-live-binds) on eligible live binds.
[Managed refill trials](BENCHMARKS.md#managed-bind-refills) found that
direct placement increased worker time more than it saved in copying.
Image files, replicas, shared uploads, bulk grants and balloon
configurations retain staging.

1. While CPUs are parked, the owner validates the split chain, copies
   the request and snapshots up to 128 writable 4 KiB pages. Require
   an independent header, distinct aligned pages and an exact full
   payload. Other layouts follow normal staging. A 4096-bit filter
   skips the duplicate search for previously unseen page buckets.
   Hits require an exact address check against earlier pages, including
   distinct pages 16 MiB apart. The worst case still costs 8,128
   comparisons, or 32,640 for the experimental 256-page limit.
2. Defer submission until the last host access to guest RAM before
   reentry. The worker checks access and file handle as usual. Its
   only guest memory operation is a write through the fixed iovec
   snapshot. The guest can change its memory but cannot redirect the
   destination after validation. The worker never interprets payload
   bytes or rereads descriptors. Keep the mapping alive through join.
3. The VM owner reserves those pages until publication. In the guarded
   harness, peer devices check ring and payload ranges before access.
   A conflicting chain rolls back its take and fails the operation.
   Block completions recheck saved destinations. No raw RAM access
   is permitted during placement. Other embedders wait for the worker
   before returning an exit.
4. Publish the staged header and actual used length, including short
   reads, with CPUs parked after completion. Reset or shutdown before
   reentry drains via staging. Shutdown after submission waits before
   releasing the queue and mapping.

The fixed vector array adds no per-request allocation or thread.
A slow read still occupies the single filesystem worker. Other
filesystem requests and shutdown can wait for it.

The [live transfer controls](BENCHMARKS.md#live-read-transfer-matrix)
use the ordinary stock guest. `-Dfs-wide=true` doubles the negotiated
read ceiling to 256 guest pages and the FS ring to 512 descriptors.
`-Dfs-deep=true` doubles that ring again, or doubles the original
256-entry ring alone. Other devices advertise and enforce 256 entries.
The shared split queue scratch capacity grows in experimental builds.
The wider reply reserves an extra 512 KiB per worker. The worker
continues to own one request at a time. Concurrent readers may queue
a successor while the worker is busy. A single blocking read still
waits for each response. On `project-rw-merge=` the owner combines
only adjacent, ascending destination pages after validation. Reservation,
write and release cover exactly the same bytes as the original vector.
No live host file mapping is retained in the guest.

The [smaller placement trial](BENCHMARKS.md#smaller-direct-reads-and-guest-concurrency)
uses `project-rw-pages=` to allow a nonzero whole-page read up to the
negotiated limit. The worker sizes the vector slice to the request
before inspecting descriptors. Any missing, partial or spare page
requires staging. A short file can still return fewer bytes at EOF.
Keep full-size placement as the default.

With `-Dfs-local-status=true` the harness can use the existing bounded
vCPU read callback for the board's VirtioFS InterruptStatus register
(Virtio 1.3 §4.2.2). The generation validation register takes priority
when configured. Only aligned 32-bit loads qualify. From peer release
through the last park acknowledgement the register is immutable. The
worker only finishes the reply. The VM owner alone publishes it, handles
InterruptACK, updates the GIC and resets the transport while parked.
Keep all these writes behind the barrier. See the [delivery measurements](BENCHMARKS.md#live-guest-reads-and-interrupt-delivery).

### Parallel host reads

The [host experiment](BENCHMARKS.md#parallel-host-reads) selects
`project-rw-parallel=` on the smoke host. For full unmerged page
vectors only, the FS worker borrows the open descriptor, reserved
guest pages and its existing reply buffer until both positional reads
return. macOS 27.2 SDK `dispatch/queue.h` defines the synchronous
`dispatch_apply_f` join. No callback outlives the request.

The prefix writes the first five eighths directly. The suffix reads
into host scratch. A short or failed prefix discards the suffix.
A failed suffix returns only the successful prefix. Otherwise copy
exactly the suffix bytes received, in validated descriptor order.
The guest cannot redirect the transfer while it runs. Keep the
single-call default. Two reads can observe different versions during
a concurrent write, and a delayed suffix can hold up a short prefix.

### Paired direct reads

The [experimental kernel](KERNEL.md#paired-direct-read-experiment) changes
only blocking direct reads into a linear user buffer on the pinned
VirtioFS path. Linux 7.4 `fs/fuse/file.c:fuse_do_direct_io` has already
prepared the first request. Require a full page-aligned chunk and at
least one more complete chunk within the same syscall. Keep writes,
vectored I/O, async callers, splice and short requests on their usual path.

1. Submit the first read with `fs/fuse/dev.c:fuse_simple_background`.
   While it runs, use a copy of the iterator to pin the next chunk with
   `FOLL_NOFAULT` via `lib/iov_iter.c:iov_iter_extract_user_pages`.
   Discard partial preparations. The next ordinary iteration can fault
   pages in if the first result warrants another read.
2. Only a full first reply permits the second submission. On EOF or
   error, release unused pins without dirtying them. Never issue a
   speculative filesystem read. This avoids writes beyond a returned
   prefix even if a host file shrinks and grows again.
3. While the second read runs, dirty and release the first destination.
   Finish the second through the usual iterator accounting, preserving
   the first result on a later error. The completion callback only
   records status and signals the reader. Drain every accepted request
   before the stack completion expires. At most two chunks are pinned
   per caller and only one request per caller is in flight.

This changes neither the wire format nor the host's authorization and
placement rules. It gives no snapshot guarantee across racing host writes.

### Shared read validation

The [read-only experiment](BENCHMARKS.md#shared-read-validation) pairs
[Generation.zig](../src/wick/host/Generation.zig) with the [experimental guest](../guest/kernel/generation.h).
The paired serial host selects [balanced validation](#balanced-live-binds) for read-only handles on live projects.

- The smoke process maps a zero-padded 16 KiB page read-only at IPA
  `0x30000000` before VM entry, below RAM and outside all queue ranges.
  Linux maps the full structure as cacheable. Five aligned little-endian
  u64 values at offsets 0, 8, 16, 24 and 32 hold the export generation,
  grant number, maximum validation age in ns, completed poll counter
  and demand flag. At offset 40 the balanced reader uses 1,024 more
  aligned u64 stamps. The 8,232-byte structure spans three 4 KiB guest
  pages. Only the host writes this memory.
  Its static lifetime covers VM destruction even after failed startup.
- Wick increments the grant at start and exit. Odd grants are active.
  The private bit 31 of FUSE OPEN output marks a watched buffered file.
  Linux snapshots its grant on successful OPEN. Buffered reads check the
  grant and reject a mismatch. This check cannot retract an in-flight read.
- The filesystem worker registers a second vnode filter on each tracked
  file descriptor, pinned through RELEASE. One consumer increments a
  single export-wide counter per event batch. Independent OPEN checks
  keep their own queue. A full batch, watch failure, revoke event or
  counter wrap disables reuse by publishing zero until teardown.
  After the vCPUs and filesystem worker stop, join any listener and
  close the queue before export destruction.
- Linux checks attributes on first read, generation change, zero or
  expiry. It remembers the validation start time only after a successful
  read with an unchanged generation. A cache hit cannot extend the
  interval. An event during a fill forces another check on the next
  read. No completed bytes are replayed.

The [poll completion experiment](BENCHMARKS.md#ordered-host-edits)
addresses a stale interval observed with the 1 ms policy. A zero poll
counter selects the original asynchronous control. In fence mode the
guest samples a nonzero counter on a potential cache hit and waits for
two completions. The first poll may already have started. Only the
listener publishes completions, after processing every event in the
batch. Linux reads the generation after observing the count. On timeout
(3 µs budget or 128 attempts) it requests attributes. The 1 ms expiry
still applies. An open-file GETATTR requests a burst of up to 16,384
immediate kevent64 calls. The listener waits up to 1 ms between bursts
when inactive. No guest-writable control memory is required.

In [demand mode](BENCHMARKS.md#demand-driven-validation) the host sets
the demand flag and leaves the completion counter at one. There is no
listener. On a potential hit Linux issues a 32-bit read at unmapped IPA
`0x30004000`. The requesting vCPU checks one immediate kevent64 batch
(up to 128 events) and publishes any change before returning one.
Linux then loads the generation. A concurrent request returns zero
without waiting, forcing GETATTR. A failed or saturated check disables
reuse for the session. The vCPU callback may only touch the queue and
validation state. It never follows guest pointers. After at most 16
local reads the CPU returns to normal exit handling. All device requests
that access guest RAM still require parking the other CPUs.

In the generation guest, buffered files on auto-invalidation mounts
refuse mmap with ENODEV and splice uses copy_splice_read to reach the
validated reader. Existing mapped pages bypass read validation entirely.
This restriction reduces compatibility. Check racing fills, concurrent
readers, timestamp collisions and grant changes in flight before any
broader use. Two completed polls cannot prove the kernel delivered every
host write event. Keep stock mounts direct.

### Balanced live binds

Managed Wick selects generation-aware reads by default for Mac bind
mounts. It requires the [paired streaming kernel](../guest/kernel/stream.sha256).
The serial generation probe also enables this policy on `project-ro` and
`project-rw`. Stock images and explicit direct exports keep direct reads.

The managed mount table uses demand mode 2. Each of the 256 slots has
a separate 64-bit lease starting at byte 8232 of the shared page. The
reader derives the slot from bits 54–61 of the read handle, which equals
the node ID and is available before Linux assigns `ff->nodeid` in OPEN.
Removal clears the lease and removes the export from request routing.
Each new grant gets a fresh odd value, including on reuse.

The lifecycle worker may retain one inactive export with regular file
lookups and no open guest handles. Only FORGET can reach it. A new
attach rechecks the source, pins it again and compares the slot, pinned
directory identity, single-file restriction and permissions. A mismatch
discards the inactive export. The filesystem lock serializes these changes
with FUSE requests. The pool and VM workers join before final teardown.

Only read-only file handles can reuse pages, regardless
of mount permissions. The active container still needs a writable grant
for each mutation.

The filesystem worker installs a replacement generation watch before
closing a descriptor with held readers during writer upgrade. Closing
can discard queued events, so the worker also clears the OPEN stamp and
invalidates the bucket. Successful pwrite and truncate invalidate before
reply, including truncation followed by a failed stat. Writer handles stay
direct. Host writers need no publishing step.

The [Linux reader](../guest/kernel/generation.h) uses private OPEN bits
31 and 29 for watched balanced files. Bit 28 enables adaptive verification
on the paired host. Check the grant before reading. Requests
up to 64 KiB or files with known size up to 64 KiB go straight to FUSE.
Larger requests use demand validation and a supplemental attribute check
about once per millisecond per open. Watch failure, contention or loss of
validation takes the direct path. Generation zero disables cache reuse
until shutdown.

The host passes the FUSE node ID as the vnode filter's kevent64 user
data. For each event in a valid batch, it atomically increments the
slot indexed by the low ten bits of that ID. Guest mutations increment
the same slot so concurrent publishers cannot overwrite one another. It releases the
validation lock after publishing every affected stamp. Linux uses the
same index from `ff->nodeid` both before and under the inode lock.
Two IDs sharing a slot invalidate together. There is no eviction or
ownership transfer, and a lost watch poisons the whole table through
the global zero check. The independent OPEN checks remain in place.
The managed publisher still advances the whole export. See the
[neighbor edit benchmark](BENCHMARKS.md#unrelated-bind-edits).

On a bucket change, the next bulk read refreshes size and discards the
inode's clean pages under the inode lock. After one second on an
unchanged bucket, the default reader instead verifies requested regions
of a fully resident, page-aligned file between 1 MiB and 1 GiB. It
tracks unchecked 16 MiB windows in a per-inode mask. Sequential reads
can check four windows together and then up to sixteen. A position
hint can only add checks. Publish the mask before the deadline, which
is shared by all windows. Hits and later checks never extend it.

Linux 7.4 `fs/fuse/virtio_fs.c:sg_init_fuse_folios` carries the locked
clean folios as inputs. Private opcode `0x57530001` uses a FUSE input
header, a `fuse_read_in`, up to 128 spans of at most 128 KiB, an output
header and one little-endian u64. Wisp snapshots the metadata and
borrows only the payload as volatile bytes. The [Wick comparison](../src/wick/host/Compare.zig)
uses four disjoint staging buffers, checks every byte with `pread` and
joins before releasing the export gate. The only success payload is
`0x574953504f4b`. Reset and shutdown drain the worker before freeing
guest memory. Missing pages, mismatches, short reads and unsupported
layouts fall back to whole-inode invalidation. The guest checks the
lease between batches and before using the result.

A host store through an
existing writable mapping can escape both vnode events and timestamp
checks. During that interval even a direct small read can see newer data
than a subsequent large read. The deadline limits reuse, without providing
a strict consistency guarantee for reads or fills in flight. Guest mmap
on buffered handles remains disabled. Use direct reads where stale data
is unacceptable. See [measurements](BENCHMARKS.md#balanced-read-only-binds).

### Cooperative generation cache

The [managed probe](BENCHMARKS.md#cooperative-generation-cache) is for a
single trusted host publisher and a read-only guest. Every content or size
change must participate, including writes through previously mapped pages.
[Gray and Cheriton on leases](https://web.stanford.edu/class/cs240/readings/leases.pdf)
explain why a lease needs control over writes. [RFC 8881 §10.2](https://www.rfc-editor.org/rfc/rfc8881.html#section-10.2)
also covers modifications outside the caching protocol. A macOS read lease
on a disposable file returned EPERM on this host. The smoke process cannot
enforce participation by arbitrary editors. Use direct reads for strict visibility.

- `project-cache-managed=/absolute/path` checks the kernel against the
  generation Image lock before boot. OPEN sets private bits 31 and 30.
  The publisher lends the host a private duplex socket on stdin. After
  finishing a batch, send ASCII P and wait for P before reporting completion
  to a reader. One blocking worker advances the shared export generation
  before acknowledging. No watcher, polling, timestamp checks or MMIO
  validation on hits. Shutdown interrupts the socket and joins the worker.
- Linux 7.4 fs/fuse/inode.c fuse_alloc_inode zeroes the private
  inode epoch. The first reader of a new generation takes the inode lock,
  resamples the generation, refreshes attributes and calls
  invalidate_inode_pages2 even on equal timestamps. Publish the sampled
  epoch only on success. All descriptors for that inode share the result.
  Reads overlapping a batch can see partial edits. No atomic snapshot,
  directory transaction or guarantee of immediate visibility before ack.
- Bad commands, lost transport and counter exhaustion retire the session
  with generation zero. After detection, new opens and managed reads fail.
  The host cannot retract bytes already returned or an in-flight read.
  A silent writer that omits P is undetectable. Use only with the harness.

### Read-only project snapshots

The optional smoke argument `project-snapshot=/absolute/path` keeps
the configured bind source for Wick's path checks. Only the private
[cloned tree](../src/wick/host/Snapshot.zig) is exposed through virtiofs.
The host reopens each relative path under the pinned source with
O_RESOLVE_BENEATH and O_NOFOLLOW_ANY. It clones regular files with
fclonefileat into a newly created mode 0700 directory in the trusted
image store. Require clone support on the same volume. Reject links,
special files, paths over 1023 bytes, more than 4096 entries or more
than 16 directory levels. Directory permissions are synthesized.
Pause writers during capture if multiple files must agree.

Only this mode can grant FOPEN_KEEP_CACHE without a watch queue.
The stock guest reuses pages across read-only container launches.
Later host edits are intentionally invisible. A new session captures
new input. After export shutdown remove the private tree, including on
startup failure. A crash can leave `.wick-input` in the store. Refuse
a collision without reusing or deleting the existing contents.
Keep this [benchmark](BENCHMARKS.md#read-only-project-snapshots) separate
from live Docker bind semantics.

Sequential snapshot reads use [bounded read-ahead](BENCHMARKS.md#snapshot-read-ahead).
The export worker tracks the previous full vector read end and file
size per descriptor slot. The first OPEN of a stream resets both.
Two adjacent 512 KiB requests allow one macOS F_RDADVISE hint for
512 KiB starting 2 MiB ahead of the current offset. Skip hints beyond
EOF. The kernel handles any asynchronous work on the host file.
No guest memory is loaned to the hint. Failure disables hints until
a fresh open and the regular preadv still runs. The
`project-snapshot-plain=` control omits hints.

[Managed publication](BENCHMARKS.md#managed-snapshot-publication) is
a separate smoke mode. The supervisor owns one private disposable store
per pinned source root. Pass `snapshot-base=0 project-publish=/absolute/path`
to capture once. For subsequent boots supply the previous generation
and a [managed workspace batch](WORKSPACES.md#managed-snapshot-batches).
The sole writer must report every changed regular file, preserve exact
path spelling and pause writes during preparation. Missing history
or layout changes trigger recapture under the same exclusive claim.
A writer reporting a false but internally consistent list can still
leave stale data. Never promote watcher hints to complete batches.

For a quiescent tree without a change list,
[snapshot discovery](WORKSPACES.md#snapshot-change-discovery)
compares small files directly and always reclones large files. Use
`project-discover=` in place of `project-publish=`. Neither mode
tracks edits during guest execution.

An exclusive rename under `.wick-publication` claims the previous
directory by source device, inode and generation. Only this private
tree may be updated. Confined source opens reject links and each
replacement requires a regular file already in the captured tree.
After clean volume shutdown and export teardown, another exclusive
rename makes the next generation available. Failures can strand a
private tree, so the supervisor discards the whole disposable store.
This protocol assumes trusted local state and provides no crash
durability. Every VM starts with a cold guest page cache.

## 12. Correctness and security

Guest-controlled memory and device requests must be treated as untrusted.

Requirements:

- Validate all guest physical addresses.
- Validate descriptor-chain lengths and bounds.
- Detect cyclic descriptor chains.
- Prevent integer overflow during address calculations.
- Enforce bounded resource consumption.
- Avoid unchecked host pointer construction.
- Isolate host filesystem access.
- Handle malformed and adversarial device requests.
- Ensure thread-safe VM and device shutdown.
- Prevent resource leaks across repeated VM lifecycle operations.

Fuzzing is particularly important for Virtio descriptor processing, MMIO dispatch, filesystem requests, device tree serialization, and custom IPC decoding.

Performance optimizations must not weaken isolation or correctness.

## 13. Initial development milestones

### Milestone 1 — Minimal execution environment

- Establish the Zig build system.
- Integrate Hypervisor.framework.
- Create and destroy a VM.
- Map guest memory.
- Execute a minimal ARM64 guest program.
- Handle basic VM exits.
- Establish automated tests on Apple Silicon.

### Milestone 2 — Linux boot

- Implement ARM64 Linux boot protocol.
- Generate a valid Device Tree.
- Implement interrupt and timer support.
- Provide early serial output.
- Boot a Linux kernel with a minimal initramfs.
- Reach a Zig-written guest PID 1.
- Support clean shutdown.

### Milestone 3 — General virtual device infrastructure

- Implement MMIO device registration.
- Implement Virtio-MMIO transport.
- Implement virtqueues.
- Establish specification-derived tests.
- Implement console, entropy, and block devices.
- Boot Linux with persistent storage.

### Milestone 4 — Container-capable guest

- Support multiple vCPUs.
- Implement networking.
- Configure Linux for namespaces, cgroups v2, OverlayFS, seccomp, and netfilter.
- Demonstrate execution of isolated Linux container processes.
- Establish baseline performance measurements.

### Milestone 5 — Host integration

- Implement filesystem sharing.
- Implement memory ballooning.
- Implement standard host–guest communication.
- Establish sustained workload and lifecycle tests.
- Validate common developer workloads.

### Milestone 6 — Specialized optimization

- Investigate custom shared-memory IPC.
- Optimize device scheduling and notification batching.
- Investigate snapshot and restoration support.
- Improve filesystem and network performance.
- Benchmark against competing VMM implementations.
- Integrate Wick as a first-class consumer.

## 14. Relationship with Wick

Wisp provides virtualization primitives. Wick provides container semantics.

Wick targets local development and testing on macOS. Prioritize running
existing Compose projects, fast edit cycles and interactive debugging.
Production deployment orchestration is outside the product scope.

Wick owns:

- Docker Engine API compatibility.
- OCI image and registry management.
- Container lifecycle management.
- A Zig guest agent.
- Linux namespace and cgroup management.
- Container networking and storage.
- BuildKit integration.
- Docker CLI, Compose, and buildx interoperability.

Wick should use a single shared Wisp VM for container workloads by default.

Use [libxev](https://github.com/mitchellh/libxev/tree/451a2bc03644c2b70fb28a808313d12989bfa8e3) for Wick event loops. The [pair worker](DETACHED.md#host-event-loop) uses its macOS kqueue backend. Keep one owner for lifecycle state, fixed capacity for in-flight operations and explicit teardown before storage reuse. Move blocking image work off that owner before expanding concurrency. For the ARM64 Linux agent, select libxev's epoll backend explicitly when migrating PID 1 from poll. Preserve the guest's bounded dispatch and control acknowledgements. Keep the vCPU and device workers independent of this loop.

Wisp must not depend on Wick or embed container-management policy in its core API.

## 15. Open technical questions

- Which Hypervisor.framework capabilities should define the minimum supported macOS version?
- What is the optimal macOS networking backend?
- Can Linux Rosetta integration be supported through direct Hypervisor.framework usage?
- What host filesystem caching model best balances performance and correctness?
- How much guest memory can be reclaimed without negatively affecting workloads?
- Does custom shared-memory IPC offer meaningful improvements over Virtio-vsock?
- What snapshot and restoration capabilities are practical under Hypervisor.framework?
- Which Linux kernel optimizations improve boot latency without compromising container compatibility?

Resolve these through small experiments and benchmarks rather than premature architectural commitments.

## 16. Technical references

### Implementations

- Kiri: https://github.com/libracoder/kiri
- libkrun: https://github.com/libkrun/libkrun
- krunkit: https://github.com/containers/krunkit
- Firecracker: https://github.com/firecracker-microvm/firecracker
- QEMU: https://github.com/qemu/qemu
- Crosvm: https://github.com/google/crosvm
- Apple Containerization: https://github.com/apple/containerization

### Specifications

- Apple Hypervisor.framework: https://developer.apple.com/documentation/hypervisor
- Linux ARM64 boot protocol: https://docs.kernel.org/arch/arm64/booting.html
- Linux kernel documentation: https://docs.kernel.org/
- ARM architecture specifications: https://developer.arm.com/documentation
- Virtio: https://docs.oasis-open.org/virtio/virtio/v1.3/virtio-v1.3.html
- Devicetree: https://www.devicetree.org/specifications/
- VirtioFS: https://virtio-fs.gitlab.io/

## 17. Development philosophy

Wisp should demonstrate that a specialized, specification-driven VMM can provide excellent performance and reliability without the complexity of a general-purpose virtualization platform.

The project should favor narrow scope, rigorous correctness, measurable performance, minimal dependencies, and deliberate control over the virtualization stack.

Performance is earned through measurement. Compatibility is earned through testing. Neither should be inferred from implementation language or architecture alone.

