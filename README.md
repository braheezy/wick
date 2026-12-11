# Wisp

Wisp is a Zig virtual machine monitor for ARM64 Linux container workloads on Apple Silicon macOS. Wick will provide the Docker-compatible container engine.

Use Zig 0.17.0. The initial build was verified on Apple Silicon with macOS 27.2.1 and the macOS 27.2 SDK.

```sh
zig build
zig build test
zig build run
```

The diagnostic currently checks the build target. The pure test requires no hypervisor access.

## Hypervisor smoke test

Run `zig build hvf-smoke` on an Apple Silicon Mac with the macOS SDK selected by Xcode Command Line Tools. The build translates the SDK headers in [bindings.h](src/hvf/bindings.h), assembles the [guest fixture](tests/fixtures/guest_exit.S), and ad-hoc signs the probe with the hypervisor entitlement. The probe maps a 16 KiB guest page and runs one vCPU to a known hypervisor call. It rejects an out-of-bounds entry after allocating VM resources, tears those resources down, and boots the fixture again in the same process. Run `zig build hvf-bindings` to regenerate the build-local bindings on their own.

On macOS 27.2.1 with SDK 27.2, the guest passed both runs and the framework reported a 65,536-byte GIC distributor region. The SDK marks the GIC query available from macOS 15.0. The probe resolves it at runtime, and the query result is a capability observation. Wisp's minimum macOS release remains open until the Linux boot path is tested.

See [NOTES.md](NOTES.md) for the architecture and [PLAN.md](PLAN.md) for implementation milestones.
