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
