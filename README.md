# Wisp

Wisp is a Zig virtual machine monitor for ARM64 Linux container workloads on Apple Silicon macOS. Wick will provide the Docker-compatible container engine.

Use Zig 0.17.0. The initial build was verified on Apple Silicon with macOS 27.2.1 and the macOS 27.2 SDK.

```sh
zig build
zig build test
zig build run
```

The diagnostic currently checks the build target. The pure test requires no hypervisor access.

## Development checks

Run `zig build check` for formatting and the pure tests. The split-queue fuzz test replays its seeds in the ordinary suite. Use `zig build test --fuzz=10000` for a bounded mutation run. The test checks that rejected chains leave guest memory and queue state intact and that valid chains publish the correct completion length.

The following reports are opt-in. Install the corresponding command on PATH before running a target.

| Command | Tool and scope |
| --- | --- |
| `zig build coverage` | [zcov](https://github.com/ericsssan/zcov) on the pure test module. Put `zig-cov` and `zig-cov-rt.o` in the same directory. For LCOV output use `zig-cov test --format=lcov --output=zig-out/coverage.lcov` after `zig build`. |
| `zig build lint` | [ZLint](https://github.com/DonIsaac/zlint) on the build script, Wisp, guest, and Wick sources. |
| `zig build complexity` | [Lizard](https://github.com/terryyin/lizard) with the Zig language reader. Check `lizard --help` for Zig support. |
| `zig build bench -Doptimize=ReleaseSafe -Dimage=/path/to/Image` | [Hyperfine](https://github.com/sharkdp/hyperfine) runs the signed Linux probe twice to warm caches and records ten runs in `boot-benchmark.json`. |

The benchmark measures process startup through guest poweroff, including Image loading and serial output. Compilation and signing happen before timing. Use the same kernel, host, and optimization mode when comparing runs. The probe also reports its internal readiness timing when run with `zig build linux-smoke`.

## Hypervisor smoke test

Run `zig build hvf-smoke` on an Apple Silicon Mac with the macOS SDK selected by Xcode Command Line Tools. The build translates the SDK headers in [bindings.h](src/hvf/bindings.h), assembles the [guest fixture](tests/fixtures/guest_exit.S), and ad-hoc signs the probe with the hypervisor entitlement. The probe maps a 16 KiB guest page and runs one vCPU to a known hypervisor call. It rejects an out-of-bounds entry after allocating VM resources, tears those resources down, and boots the fixture again in the same process. Run `zig build hvf-bindings` to regenerate the build-local bindings on their own.

On macOS 27.2.1 with SDK 27.2, the guest passed both runs and the framework reported a 65,536-byte GIC distributor region. The SDK marks the GIC query available from macOS 15.0. The assembly probe resolves it at runtime.

## Linux boot smoke test

With `dtc` on your PATH and an uncompressed ARM64 Linux `Image`, run:

```sh
zig build linux-smoke -- /path/to/Image
```

The build compiles the [device tree](guest/platform.dts) and packages a static Zig [PID 1](guest/init.zig) in a deterministic newc initramfs. The probe boots at EL1 with one vCPU, 256 MiB of RAM, an in-kernel GICv3, and a polling 8250 console. PID 1 sleeps briefly to exercise the virtual timer, prints `WISP_PID1_READY`, and requests a PSCI poweroff through Linux. The host requires both readiness and shutdown. The Linux probe uses the macOS 15.0 GIC APIs and has been tested on 27.2.1.

The reference image is Ubuntu Noble ARM64 `6.8.0-117-generic` (Ubuntu build `6.8.0-117.117`). The tested artifact came from the local Colima boot partition. To reproduce it, extract the corresponding Ubuntu package's `boot/vmlinuz-6.8.0-117-generic` and decompress it with `gzip -dc vmlinuz-6.8.0-117-generic > Image`. Verify the digest before comparing measurements. [Ubuntu package](https://packages.ubuntu.com/en/noble-updates/arm64/linux-image-6.8.0-117-generic/download)

| Reference artifact | SHA-256 |
| --- | --- |
| Decompressed `Image` | `ce3cccafc326c6e1cf88a35e2976df1c084f5b1349abc70d0c94f7573181450e` |
| `config-6.8.0-117-generic` | `674a12de6965a79b143d40ac67188b2db06d6fa64994dd2c25458e3cf1e8ae41` |

Other kernels need built-in ARM GICv3, architected timer, PSCI, 8250 console and DT serial support, initramfs, and ELF support. The probe logs VM setup time and elapsed host time from vCPU entry to the readiness marker. Setup timing starts after the boot artifacts are loaded. The reference kernel and verbose console are intended for bring-up measurements.

## Virtio block smoke test

Run `zig build linux-smoke -Dblock=true -- /path/to/Image` with the reference kernel. This requires built-in Virtio-MMIO, Virtio block, Virtio console, and devtmpfs. The first guest writes a sector to a fresh 4 MiB temporary file and calls fsync. The host synchronizes the shared mapping on flush, tears down the VM, and remaps the file for a second guest. That guest must read the expected contents and print `WISP_DISK_OK`. The file is unlinked immediately and released on process exit. A dedicated worker handles reads, writes, and flushes. The worker processes up to eight requests in FIFO order per wakeup. The batch shares a disk-sized staging buffer plus 17 bytes for one header and status. Requests that do not fit the remaining space wait for the next batch. The vCPU thread snapshots writes and publishes completed reads. Shutdown drains the accepted batch and joins the worker before unmapping memory.

Both guests open `/dev/hvc0` and send `1 HELLO`. The host sends `1 PING N` and expects `1 PONG N` with the same single-digit boot ID. Frames are newline terminated with at most 32 bytes before the newline. Each boot has one request and a 30-second watchdog. Reset clears partial frames and shutdown with an unanswered request fails the probe.

## Wick fixture

Run `zig build linux-smoke -Dwick-replay=true -- /path/to/Image` to exercise the Docker Engine v1.52 create, attach, wait, and start handlers over Unix socket pairs. The replay checks multiplexed stdout and stderr, exit code 7, and automatic removal across two runs in one VM. This is a synthetic API sequence.

For a live CLI check, start `zig build linux-smoke -Dwick=true -- /path/to/Image`. In a second terminal export the printed `DOCKER_HOST` value and run this command twice within the probe's 120-second timeout.

```sh
docker run --rm --network none wick-fixture:latest
```

Each invocation should print `wick stdout` and `wick stderr` on their respective streams and exit with status 7. The probe ends after two runs. The only image is a bundled static executable under a read-only-to-the-child initramfs directory. Wick runs it as UID 65534 with a separate root and PID, mount, IPC, UTS, and network namespaces. This fixture handles fixed, bounded output and a single foreground client. Registry pulls, arbitrary commands, cgroup limits, OverlayFS layers, and seccomp profiles remain outside this probe.

See [NOTES.md](NOTES.md) for the architecture and [PLAN.md](PLAN.md) for implementation milestones.
