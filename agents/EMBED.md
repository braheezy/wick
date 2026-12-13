# Embedding Wisp on Apple Silicon

[examples/embed.zig](../examples/embed.zig) is a one-vCPU host using the public
`wisp` module. Its [PID 1](../examples/init.zig) runs directly from an
initramfs. Neither executable imports Wick. Use Zig 0.17.0, macOS 15 or newer
with the in-kernel GIC, Xcode command line tools and `dtc`. The build signs a
copy of the host with [the hypervisor entitlement](../src/hvf/entitlements.plist).

Supply a trusted uncompressed ARM64 Linux Image with initramfs, PSCI, GICv3
and 8250 console support. Disk mode also needs devtmpfs, Virtio MMIO and
Virtio block built in. The tested Ubuntu 6.8.0-117-generic Image has SHA-256
`ce3cccafc326c6e1cf88a35e2976df1c084f5b1349abc70d0c94f7573181450e`.
The caller supplies and verifies the kernel.

```sh
kernel=/absolute/path/to/Image
work=$(mktemp -d)
zig build embed -Dembed-ram-mib=384 -Dvm-recovery=true -- "$kernel" "$work/disk.raw"
zig build embed -Dembed-disk=false -Dembed-ram-mib=192 -- "$kernel"
```

Disk mode creates a private 4 MiB file and refuses an existing path. The first
guest writes one sector at byte 4096, calls fsync and reports `WISP_WROTE`.
The host checks for a Virtio flush, tears down the VM and mapping and opens a
fresh mapping of the same file. The second guest checks the contents and
reports `WISP_RESTORED`. The file remains available for inspection. Diskless
boots report `WISP_READY` twice. Every boot requires guest poweroff. A watchdog
requests stop after ten seconds.

The optional recovery check runs before Linux. It forces a bad device attachment
after vCPU and block worker creation, verifies rollback, then tests device reset
and cross-thread shutdown with writes pending. Omit the flag for ordinary use.

## Caller responsibilities

1. Import the package's `wisp` module into the host executable and sign the
   resulting binary. Keep lifecycle and MMIO calls on a single owner thread.
2. Pass `Vm.init` a kernel, matching DTB, initramfs and `ram_mib`. Wisp copies
   the bytes. RAM defaults to 256 MiB and accepts even sizes from 128 through
   1024 MiB. Use `Vm.boot.calculate` for placement. The final two 2 MiB regions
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
`zig-out/embed.cpio` without starting a VM. Use the same RAM and disk options
as the host. The build overlays [platform.dts](../guest/platform.dts) with the
selected memory layout and packs the Zig guest using [archive.zig](../guest/archive.zig).

Two builds with separate local caches, default options, Zig 0.17.0 and dtc
1.8.1 produced these SHA-256 digests on the reference Mac.

```text
395aa65058137d4425042bb0077b690affdd904e5e4a1e24acb3ecf047fcb369  embed.dtb
97204e79b5d24e3070ee4fba9a921e23bb951905edc170458e1ec4f1f286ddf5  embed.cpio
```
