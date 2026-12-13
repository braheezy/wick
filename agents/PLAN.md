# Wisp and Wick product roadmap

**Next milestone — run Alpine from a clean Wick installation on Apple Silicon.**

```sh
docker run --rm alpine echo "hello from wisp"
```

Use the stock Docker CLI pointed at Wick. The first invocation must pull a real Linux ARM64 image. The second must reuse the cached image and warm VM. Both print exactly `hello from wisp` on stdout, exit zero and leave no container behind.

## Starting point

Wisp boots ARM64 Linux through Hypervisor.framework and has working block storage, guest control and read-only host exports. Wick has exercised a preloaded namespace fixture, concurrent jobs and streaming through a subset of Docker Engine API v1.52. The stock CLI against a named socket remains unverified because the development sandbox blocked binding. Replay tests remain useful but cannot close that gap.

Keep virtualization and devices in Wisp. Wick owns the Docker API, images and container policy. See [NOTES.md](NOTES.md) for architecture and [HISTORY.md](HISTORY.md) for prototype measurements and experiments.

## 1. Run a real image through Wick

Work through these integration steps in order. They share the Alpine acceptance test above.

1. **Connect the CLI.** Start Wick with one reusable VM and a per-user Unix socket. On a Mac that permits binding, run the existing preloaded fixture twice through the stock CLI. Verify negotiation, attach, stdout and stderr, exit status and removal. Capture the missing-image and pull requests that the CLI actually sends.
   - **Verified over connected Unix streams.** Docker CLI 29.10.2 ran the fixture twice in one VM, with separate output streams, exit 7 and `wait?condition=removed`. Missing Alpine triggered `POST /images/create?fromImage=docker.io%2Flibrary%2Falpine&tag=latest`. Without a configured image store Wick returns 501. Run `zig build wick-cli -Dwick=true -Doptimize=ReleaseSafe -- /path/to/Image` for the outstanding named-socket check. Append `--connected` to use a local dial-stdio test adapter without binding.
2. **Pull Alpine.** Implement anonymous registry authentication, ARM64 manifest selection and verified, bounded downloads of config and layers. Store content by digest and publish the image only after verification. Test corrupt blobs, interrupted pulls and cache reuse. Record the resolved digest for repeatable tests.
   - **Implemented, live verification open.** `zig build wick-pull -- /absolute/existing/private/store alpine latest` resolves the tag and records the ARM64 manifest digest in `ref-alpine@latest`. The foreground probe accepts a trailing `store=/absolute/path`. Append `--pull` to the CLI check for a disposable `docker pull alpine` test. Docker Hub DNS failed on the test host. Both subsequent fixture runs passed. Offline tests verified platform selection, interrupted and corrupt downloads, atomic publication and cache reuse.
   - Initial scope is anonymous Docker Hub official images, multi-platform indexes, SHA-256 and gzip layers. Limits are 512 KiB per metadata object, 32 layers, 16 MiB per compressed layer, 128 MiB total compressed layers and a 15 s pull deadline. Verify uncompressed diff IDs during extraction. Always recheck local content before launch.
3. **Launch the image.** Assemble the root filesystem safely, including layer deletions and a private writable layer. Apply image defaults and command overrides. Use the guest launcher to isolate mounts and processes, reap children and report exit status. Keep registry access on the host so this command needs no guest internet access.
   - **Verified offline on Apple Silicon.** Docker CLI 29.10.2 ran a two-layer ARM64 image twice with different arguments. The guest checked file replacement, whiteouts, an opaque directory, symlink execution, working directory and private writes. Wick rechecks digests and stages uncompressed layers through a private read-only VirtioFS export on each create. Each child extracts into fresh tmpfs. This prototype trades repeated work for isolation and uses no persistent writable layer.
   - Run `zig build wick-cli -Dwick=true -Dtree=true -Dfs-root=/absolute/scratch -Dfs-module=/path/to/virtiofs.ko -Doptimize=ReleaseSafe -- /path/to/Image --connected`. Supply an existing scratch directory. Append `--failures` to check missing exec (127), stderr and nonzero exit (9) in one VM. Append `--pull` instead for the cold and warm Alpine commands. Omit `--connected` for a named socket. Live Alpine remains blocked by DNS here.
   - Limits include one foreground command at a time, 32 MiB per expanded layer and 64 MiB total, regular files, directories and symlinks, UID/GID 65534, isolated networking, five seconds including guest extraction and a single newline-terminated line of up to 24 bytes per stream. General OCI and Docker compatibility remain open.
4. **Prove cleanup and reuse.** Run the cold and warm commands above against Wick. Also verify a nonzero exit, separate stderr, a missing executable and guest disconnect. Check that one run cannot see another's writes and that failed starts release resources. Record the CLI, API, kernel and image versions plus first-run and warm timings.

   - **Verified with the offline image.** Append one of `--repeat`, `--timeout`, `--overflow` or `--disconnect` to the image test above. The first three require one boot. After a timeout (124) or excessive output (125), the next command must succeed. The disconnect probe powers off after the command runs but before exit delivery. Wick reports 125, retires the ID and releases the staged file after VM teardown. It keeps the endpoint and boots one replacement for the next request. Never retry an interrupted command automatically.
   - Docker CLI 29.10.2, Engine API v1.52, Ubuntu ARM64 6.8.0-117-generic, ReleaseSafe. One `--repeat` sample of `wick-test:latest` (manifest `sha256:8d615c4445026b8454ad326ff67d6d4a25b1ce1c752af46a13fc18a43b018ecc`) took 388 ms first and 260 ms warm. This times each Docker process including the connected test adapter, starting after Linux begins init. Both runs use a seeded store. Cold Alpine pull and named-socket verification remain open.

Keep this path general enough to run another ARM64 image without code changes. Defer unrelated VM features and tuning until a workload needs them.

## 2. Make Wisp independently usable

Provide a reproducible kernel and initramfs build and a documented embedding example. Let callers configure CPU count, RAM, storage and devices. Complete multi-vCPU startup, interrupts, stop and teardown. Keep benchmark fixtures outside the normal launch path.

**Done when** a standalone caller boots Linux without Wick on one and multiple vCPUs, persists disk writes across restart, recovers from partial startup and shuts down with I/O pending. Verify resource release over repeated cycles.

## 3. Support everyday Docker workflows

Extend Wick to long-running containers, image and container inspection, logs, exec, signals, removal and persistent named volumes. Enforce namespace, capability, cgroup and seccomp policy. Add DNS, outbound connectivity, guest network isolation and explicit host port publishing.

**Done when** a stock CLI can start a detached service, reach it on a published localhost port, inspect it, read logs, execute a command, stop and remove it. Recreate it with the same volume and verify the data survived. Check resource limits and cleanup after a Wick restart.

## 4. Make shared projects correct and fast

```sh
docker run --rm -v "$PWD:/workspace" -w /workspace alpine ls
```

Start with a disposable project. Support explicit read-only and writable bind mounts, directory confinement, ordinary host edits and guest writes. Keep dependency caches and build artifacts on guest-native volumes where appropriate.

**Done when** both sides observe creates, same-size edits, atomic replacements, renames and deletions without editor cooperation. Test symlink escapes, denied writes and concurrent changes. Verify Git status and incremental build output against clean references. Measure latency against guest-local storage before adopting caching or synchronization changes.

## 5. Validate a developer stack and compare performance

Run a pinned Compose project with two services, service discovery, a published port, a source mount and persistent data. Verify `docker compose up`, edits, restart and `docker compose down`. Track buildx separately when a selected workflow needs it.

**Done when** the stack passes end to end and a reproducible comparison against Kiri and Colima covers cold boot, warm start, pull and extraction, idle CPU and memory, Git, incremental builds, networking and concurrent jobs. Match hardware, VM resources, image digests and cache states. Report medians, tail latency, failures and configuration differences. The goal is to match or beat Kiri on most agreed workloads. Report wins and regressions explicitly.

## Keeping the plan focused

Collect baseline timings as each workflow becomes runnable. A benchmark finding becomes implementation work when it blocks correctness or explains a measured product gap. Keep experiments and raw results separate from this roadmap. Close milestones with evidence from the named workflows and record any remaining limitations.
