# Embedding Wisp on Apple Silicon

[examples/embed.zig](../examples/embed.zig) runs one to four vCPUs using the public
`wisp` module. Its [PID 1](../examples/init.zig) runs directly from an
initramfs. Neither executable imports Wick. Use Zig 0.17.0, macOS 15 or newer
with the in-kernel GIC, Xcode command line tools and `dtc`. The build signs a
copy of the host with [the hypervisor entitlement](../src/wisp/hvf/entitlements.plist).

For a separate Zig application, declare the `wick` package as a dependency
in `build.zig.zon`. In `build.zig`, add its public module to the application
module using the same target and optimization mode.

```zig
const wick = b.dependency("wick", .{ .target = target, .optimize = optimize });
app.addImport("wisp", wick.module("wisp"));
```

Then use `const wisp = @import("wisp");` in the application. The module
provides the generated device and host bindings and links Hypervisor.framework.

Use [the pinned kernel build](KERNEL.md) for Linux 6.12.121-wisp or supply
a trusted uncompressed ARM64 Linux Image with initramfs, PSCI, GICv3 and
8250 console support. Multiple CPUs require SMP support. Disk mode also
needs devtmpfs, Virtio MMIO and Virtio block built in. The alternate Ubuntu
6.8.0-117-generic Image has SHA-256
`ce3cccafc326c6e1cf88a35e2976df1c084f5b1349abc70d0c94f7573181450e`.
The build verifies Wisp’s kernel. Callers verify alternate kernels.

```sh
zig build kernel
kernel="$PWD/zig-out/kernel/Image"
work=$(mktemp -d)
zig build embed -Dembed-ram-mib=384 -Dvm-recovery=true -- "$kernel" "$work/disk.raw"
zig build embed -Dembed-disk=false -Dembed-ram-mib=192 -Dembed-cpus=3 -- "$kernel"
zig build embed -Doptimize=ReleaseSafe -Dembed-cpus=4 -Dembed-boots=20 \
  -Dvm-recovery=true -- "$kernel" "$work/restarts.raw"
```

PID 1 checks its affinity mask, migrates to every configured vCPU and
verifies the current CPU after each move. It stays on the last CPU for disk
I/O and poweroff. The standalone DTB uses quiet kernel logging to reduce
serial exits. The smoke probe retains verbose early console output.

The [mapped disk](../src/wisp/hvf/FileDisk.zig) uses page-aligned synchronous
`msync` on writes tracked by the [block device](../src/wisp/virtio/block.zig).
Only the device may modify the mapping during use. The first flush covers
the full image. Later flushes merge adjacent or overlapping pages and
fall back to the entire image above 32 disjoint ranges. Failed flushes
retain every range for retry. Writes without negotiated FLUSH still sync
before completion. These checks cover VM restart and mapping lifetime.
No physical power-loss guarantee has been tested.

Disk mode creates a private 4 MiB file and refuses an existing path. The first
guest writes one sector at byte 4096, calls fsync and reports `WISP_WROTE`.
The host checks for a Virtio flush, tears down the VM and mapping and opens a
fresh mapping of the same file. The second guest checks the contents and
reports `WISP_RESTORED`. The file remains available for inspection. Diskless
boots report `WISP_READY` on each boot. Every boot requires guest poweroff. A watchdog
requests stop after ten seconds.

The optional recovery check runs before Linux. It forces a bad device attachment
after vCPU and block worker creation, verifies rollback, then tests device reset
and cross-thread shutdown with writes pending. In disk mode it also boots
Linux with a disposable RAM disk, requests stop from another thread while a
block request awaits publication and verifies teardown. Omit the flag for
ordinary use.

## CPU ownership and restart measurements

Set `Vm.Images.cpu_count` or `-Dembed-cpus` to 1 through 4. The default is 1.
The generated DTB uses contiguous CPU IDs starting at zero and a 128 KiB GIC
redistributor region per CPU. Wisp checks the host limits at startup. CPU
hotplug and suspend are outside this implementation.

Each secondary thread creates and destroys its own vCPU. PSCI CPU_ON releases
it for execution. The owner runs CPU 0 and dispatches device accesses for
all CPUs. When any CPU exits, the owner parks its peers before returning to
the caller. Each peer can retain one pending exit and receives its own register
result before reentry. This keeps guest RAM stable during queue validation.
The synchronization cost grows with the number of active CPUs and exits.
When a peer misses a wakeup, the owner retries the interrupt up to eight
times at 10 ms intervals. A stop request interrupts every vCPU. The owner
must still wait for acknowledgement before granting access to guest RAM.

`-Dembed-boots` accepts 2 through 255 cycles and defaults to 2. Longer runs
sample host process resident and virtual bytes after each VM teardown.
Timing starts before VM creation and ends after disk unmap. It excludes
compilation, kernel file loading, disk creation and recovery checks.

On the reference Mac, the four-CPU command above ran sequentially with each
kernel, the same executable, 256 MiB of RAM, quiet serial logging and a new
4 MiB disk per series. The compiler VM was stopped.

| Kernel | Boots | Median lifecycle | Range | Process RSS after first and last teardown |
| --- | ---: | ---: | ---: | --- |
| Linux 6.12.121-wisp | 20 | 17 ms | 15–31 ms | 14,008,320 → 14,319,616 bytes |
| Ubuntu 6.8.0-117-generic | 20 | 309 ms | 300–320 ms | 65,814,528 → 66,043,904 bytes |

Virtual size stayed constant within each series. RSS includes the kernel
image retained by the caller. Kernel version and configuration both differ.
These timings measure a complete short guest lifecycle, including PID 1
affinity checks and disk I/O. They do not measure container startup or
establish a comparison with Kiri.

An earlier Ubuntu run stalled in the peer parking barrier after eight
boots. After adding wake retries and interrupting all CPUs on stop, two
Ubuntu series completed 20 boots apiece. A separate 100-boot Wisp run
completed with resident memory up 344,064 bytes and virtual size up
16,384 bytes between the first and last samples. This does not rule out
small leaks or guarantee recovery from an unresponsive hypervisor.

## Caller responsibilities

1. Import the package's `wisp` module into the host executable and sign the
   resulting binary. Keep lifecycle and MMIO calls on a single owner thread.
2. Pass `Vm.init` a kernel, matching DTB, initramfs and `ram_mib`. Wisp copies
   the bytes. RAM defaults to 256 MiB and accepts even sizes from 128 through
   8192 MiB. Use `Vm.boot.calculate` for placement. The final two 2 MiB regions
   hold the DTB and initramfs respectively. The caller owns DTB contents.
3. Attach optional block and filesystem devices through `Vm.start`. For a raw
   file use `FileDisk.init` with a stable writable file of whole 512-byte
   sectors. Exclude truncation and other writers until unmap. Keep device
   objects at stable addresses. Build synchronous console, network or balloon
   devices over this VM's RAM and select them on `Board`. The network slot can
   alternatively hold a second console.
4. Loop on `Vm.next`. For each MMIO exit call `Board.access`, pass the returned
   value to `Vm.complete` once and consume optional UART output. Resume after
   progress. End the loop on poweroff or error.
5. Join callers of `requestStop` and `interrupt` before `Vm.deinit`. Deinit
   stops workers and releases the VM, including after failed startup. Then
   call `FileDisk.deinit` and close the caller-owned file.

## Guest artifacts

`zig build embed-artifacts` installs `zig-out/embed.dtb` and
`zig-out/embed.cpio` without starting a VM. Use the same CPU, RAM and disk options
as the host. The build overlays [platform.dts](../guest/platform.dts) with the
selected memory layout and packs the Zig guest using [archive.zig](../guest/archive.zig).

Two builds with separate local caches, default options, Zig 0.17.0 and dtc
1.8.1 produced these SHA-256 digests on the reference Mac.

```text
e51a4f58690e337e6f74f60627cb2f5625c3c7b764950bd315dddb6dce457566  embed.dtb
d4fb89c3b9ee5fe1ce77137b3b9c5f52164820074efbacf278698faebe682506  embed.cpio
```
