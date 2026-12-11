# Wisp

Wisp is a Zig virtual machine monitor for ARM64 Linux container workloads on Apple Silicon macOS. Wick will provide the Docker-compatible container engine.

Use Zig 0.17.0. The initial build was verified on Apple Silicon with macOS 27.2.1 and the macOS 27.2 SDK.

```sh
zig build
zig build test
zig build run
```

The diagnostic currently checks the build target. The pure test requires no hypervisor access.

See [NOTES.md](NOTES.md) for the architecture and [PLAN.md](PLAN.md) for implementation milestones.
