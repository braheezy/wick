# Wick layout and checks

Keep the Zig module roots in `wick/` so each can import its subsystems.
`WickRoot` in [build.zig](../build.zig) supplies the paths for the build and
the file list for `zig build wick-layout`. This check also runs with
`zig build check` and catches new top-level Zig helpers, Python scripts and
headers.

| Directory | Responsibility |
| --- | --- |
| engine | Host requests, container creation, sessions, execution and logs |
| container | Launch settings, identity, mounts, limits and policy |
| guest | Linux processes, isolation, cgroups and the service loop |
| transport | Shared frames, rings and slot addressing |
| images, volumes, workspace | Image storage, named volumes and source synchronization |
| network | Publishing, NAT, bridges and discovery |
| compose, builder, monitor | Project workflows, builder support and monitoring |
| abi | Header inputs to Zig translation |
| replay, harness | Replay implementations, workload probes and cross-subsystem test scripts |

## Complexity

Run `zig build wick-quality` for Wick changes. It runs the normal checks
and [the Wick function limits](../wick/harness/complexity.py). The gate uses
Lizard 1.26.2 from Python 3 when installed (`python3 -m lizard --version`).
Otherwise it runs the same version through uvx, which may download it once.

Keep functions below the safety limits of 50 cyclomatic complexity points
and 120 non-comment lines. These are upper bounds. Prefer small functions
with explicit ownership and clear error paths. Lizard estimates complexity
from tokens and can misidentify Zig declarations. Review the source when
a warning fires.

Existing exceptions are keyed by file and function. When a function
improves, lower its allowance or remove it when it meets both limits.
Investigate new violations before changing thresholds. The repository-wide
`zig build complexity` report lists warnings without enforcing the Wick
limits. It prefers a `lizard` executable on PATH, then uses the gate's lookup.

## Other tools

- `zig build lint` requires ZLint. Review warnings in changed files because
  the command exits successfully when there are only warnings.
- `zig build coverage` requires zig-cov. The instrumented test root is
  `src/wisp.zig`. This does not measure the separate Wick test suites.
- `zig build test --fuzz=10000` exercises Wisp fuzz tests after queue changes.
- `zig build bench -Dimage=/absolute/path/to/Image` uses Hyperfine for boot
  timing. See [benchmarks](BENCHMARKS.md) for container workloads.

## CI and Homebrew releases

[CI](../.github/workflows/ci.yml) runs on Apple Silicon macOS without a VM.
Keep the Zig pin in `build.zig.zon`, CI archive digest and
[formula template](../.github/homebrew/runtime.rb) aligned. Protect
`v*` tags and restrict reviewers of the `release` environment.
Set the `HOMEBREW_APP_CLIENT_ID` variable and `HOMEBREW_APP_PRIVATE_KEY`
secret for a GitHub App with contents write access to the tap.

1. Push a protected version tag on tested main. Stable tags publish automatically.
2. The [release workflow](../.github/workflows/release.yml) builds and checks
   both ARM64 kernels, builds a macOS 26 Apple Silicon bottle, uninstalls the
   source build, pours the bottle and runs offline formula tests. Kernel
   source, configurations, license and binaries ship as release assets.
3. Review the pending tap deployment. Only stable versions update
   `Formula/wick.rb`. Keep all binary artifacts out of the tap.
4. Verify with `brew install --force-bottle braheezy/tap/wick`, then
   `brew test braheezy/tap/wick`. On a Mac with virtualization and network
   access, run `python3 -B wick/harness/installed_test.py "$(command -v wick)"`.
   This test uses a temporary HOME including its own Docker context.

### Local runtime

`wick run --rm alpine echo hello` starts one engine under `~/.wick` and
creates a private socket, a persistent image store and a sparse 1 GiB
volume disk. No login agent or environment export is required. Native
Compose uses the same engine. An explicit DOCKER_HOST selects a separate
endpoint. `wick docker setup` creates a context without switching to it.
Use `docker --context wick ps` with the engine running. External clients
cannot cold-start Wick. Wick uses its own socket client for containers and ships
Python modules in libexec for resource, registry and build operations.
The bottle includes BuildKit v0.26.2 buildctl. For source builds, put that
binary in zig-out/libexec or on PATH. The Docker CLI is optional for
interoperability tests. Engine API support still determines which requests work.

- `wick engine status` is passive. Use `doctor`, `logs` or `socket` for diagnosis.
  `wick engine logs` reads the last 100 lines of `~/.wick/wick-engine.log`
  directly, including any unfinished final line.
- `wick engine config --cpus 4 --memory 4G --idle-seconds 600` saves settings.
  Apply with `wick engine restart` after stopping workloads. Defaults are
  two CPUs, 8 GiB, 32 slots and ten minutes idle. Zero disables the timer.
  Only empty pools can stop automatically. Stopping the engine discards
  live container state. Images and named volumes survive.
- `wick engine restart --project-ro "$PWD"` grants a single project root
  for that session. Use `--project-rw` only for intentional writable access.
- `wick engine autostart on` opts in to startup at the next login for Homebrew
  installs. Use `wick engine autostart off` to remove Wick's LaunchAgent.
- First build downloads the checksum-pinned BuildKit payload and creates
  a private sparse 16 GiB cache disk. Buildx connects to the local builder
  VM, which powers down independently after idle. Explicit builder choices
  retain the existing external Buildx path.
