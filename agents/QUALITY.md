# Wick layout and checks

Keep the Zig module roots in `src/wick/` so each can import its subsystems.
`WickRoot` in [build.zig](../build.zig) supplies the paths for the build and
the file list for `zig build wick-layout`. This check also runs with
`zig build check` and catches new top-level Zig helpers, Python scripts and
headers.

| Directory | Responsibility |
| --- | --- |
| host | VM launcher, filesystem exports, event feeds and shutdown |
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

For changes to Wick guest userspace, `zig build wick-guest-check -Dwick=true`
cross-compiles the ARM64 Linux init executable and guest agent without a
kernel build or VM boot. This checks compilation only.

Run `zig build wick-quality` for Wick changes. It runs the normal checks
and [the Wick function limits](../src/wick/harness/complexity.py). The gate uses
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
  `src/wisp/root.zig`. This does not measure the separate Wick test suites.
- `zig build test --fuzz=10000` exercises Wisp fuzz tests after queue changes.
- `zig build bench -Dimage=/absolute/path/to/Image` uses Hyperfine for boot
  timing. See [benchmarks](BENCHMARKS.md) for container workloads.

## CI and Homebrew releases

### Local checks and releases

On Apple Silicon macOS 26 or later, install Xcode Command Line Tools,
Homebrew, Task, Python 3, dtc, the Zig version from `build.zig.zon` and
either Lizard 1.26.2 or uvx. Run from the repository root.

```sh
task ci
```

This runs [the same script as Actions](../.github/ci.sh) against the working
tree. It checks the release tooling, Zig formatting, layout, complexity and
tests, the ReleaseSafe binaries and their linked libraries, offline CLI and
registry fixtures, config parity with checksum-pinned Docker Compose, and
the generated documentation site. It needs network access for dependencies
and Compose. It leaves the HTML in `zig-out/pages`. Pages deployment and
the scheduled upstream compatibility update remain separate workflows.

**Build and publish from the Mac** with a signed-in GitHub CLI and an
`origin` that can create protected version tags in `braheezy/wick`.
Use a clean checkout of the commit to release. The following example
publishes a stable release, then updates the separate Homebrew tap.

```sh
task release TAG=v1.2.3
task release:tap TAG=v1.2.3
```

`task release` runs the checks, builds the assets, pushes only the named
tag and creates the GitHub release. The commit can be ahead of GitHub's
`main`. No branch is pushed and no hosted runner is needed. A suffix such
as `-rc.1` creates a prerelease. Skip the tap step for prereleases.

**Stage without publishing** to inspect the files first.

```sh
task release:prepare TAG=v1.2.3-rc.1
cat zig-out/releases/v1.2.3-rc.1/manifest.json
```

Staging runs CI in a clean clone. It reuses `zig-out/kernel-stream` and
`zig-out/kernel-builder` only when the images and configurations match the
checked-in hashes. For missing or stale outputs, start an ARM64
[BuildKit worker](KERNEL.md) with `wick buildx inspect --bootstrap` or set
`BUILDKIT_HOST`. Set `WICK_KERNEL_CACHE=` to force the kernel build steps.
To reuse a downloaded Linux 7.4 source archive, set `WICK_LINUX_SOURCE` to
its absolute path. Both the download and the local file undergo the same
checksum check.

A disposable Homebrew installation builds from `git archive HEAD`, bottles
Wick, uninstalls the source build, pours the bottle and runs `brew test`.
Its prefix, cache, logs and trust settings live in a private directory
under `/Users/Shared` for the duration of the build. Homebrew requires the
prefix to be outside directories writable by its build sandbox.
The bottle targets the build Mac's OS version. Use macOS 26 for the
`arm64_tahoe` bottle that Actions produces. A macOS 27 build produces
`arm64_golden_gate`. The output directory contains the bottle, kernel
archive, corresponding source archive and a manifest of the commit and
SHA-256 digests. Staging creates no remote tag or release. Move an existing
version directory aside before rebuilding it.

**Publish staged files** with `release:publish`. The combined `release`
task also reuses a completed stage. Keep HEAD at the tested commit.
Uncommitted edits are excluded from the existing stage.

```sh
task release:publish TAG=v1.2.3-rc.1
```

Publication verifies the manifest, asset digests and active tag protection.
It pushes an annotated tag if absent, checks the remote tag's commit and
publishes the three assets with generated release notes. The annotation
lets Actions skip the hosted build and tap jobs. Older revisions can still
show a failed hosted ancestry check when released ahead of `main`.

`task release:tap` requires write access to `braheezy/homebrew-tap`.
It verifies the tag, the published asset digests and the stable release
metadata before updating only `Formula/wick.rb`. It uses the same formula
generator and file revision check as Actions.

To recover a release whose hosted build stalled, cancel that build before
publishing, check out its tag and use the same two tasks. An existing tag
must resolve to the tested commit. The command never moves a remote tag or
replaces an existing release. If an upload was interrupted, inspect the
GitHub draft and uploaded assets before retrying.

### Hosted releases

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
   access, run `python3 -B src/wick/harness/installed_test.py "$(command -v wick)"`.
   This test uses a temporary HOME including its own Docker context.
   Run `python3 -B src/wick/harness/upgrade_test.py zig-out/bin/wick` with a
   complete runtime to test Homebrew cleanup, idle shutdown and explicit
   restart. Optionally append the previous installation's `bin/wick` and
   the v0.3.0 client to reproduce the original failure in a temporary HOME.

### Testing on a second Mac

With both pinned kernels in `zig-out/kernel-{stream,builder}/Image`, build a
separate prefix for Apple Silicon Macs running macOS 26 or later. Use an
installed SDK path for `SDKROOT`.

```sh
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)" zig build wick-runtime \
  --prefix zig-out/wick-dev -Dtarget=aarch64-macos.26.0 -Dcpu=baseline \
  -Dmanaged=true -Doptimize=ReleaseSafe
cp LICENSE zig-out/wick-dev/share/wick/
COPYFILE_DISABLE=1 tar -czf zig-out/wick-dev.tar.gz -C zig-out wick-dev
scp zig-out/wick-dev.tar.gz test-mac:
```

On the test Mac, extract into a fresh directory. Run `wick-dev/bin/wick
engine doctor` from there. Keep `bin`, `libexec` and `share` together.
The portable build uses the same per-user engine and data as Homebrew Wick.
Use a temporary HOME for isolated tests.

### Local runtime

`wick run --rm alpine echo hello` starts one engine under `~/.wick` and
creates a private socket, a persistent image store and a sparse 32 GiB
volume filesystem. No login agent or environment export is required. Native
Compose uses the same engine. An explicit DOCKER_HOST selects a separate
endpoint. `wick docker setup` creates a context without switching to it.
After idle shutdown, `docker --context wick ps` or Compose wakes the VM
through the existing per-user listener. An explicit `wick engine stop`
closes the socket. Run `wick engine start` to restore it.
Wick handles containers, resources, registry operations
and build orchestration in Zig. Python is only used by development tools.
Run `python3 -B src/wick/harness/disk_roots_test.py zig-out/bin/wick` with
a complete managed runtime, Docker CLI, hypervisor access, registry access
and 6 GiB free. It seeds a synthetic 2,112 MiB layer over Alpine in a
temporary home, exercises a 2 GiB guest and checks volume persistence
across engine restart. Add `--wide` with 16 GiB free to exercise a
4,160 MiB file in a gzip layer that exceeds 4 GiB even before decoding.

The native BuildKit client is part of Wick. The only libexec binaries are
wick-engine and wick-builder. The Docker CLI is optional for
interoperability tests. Engine API support still determines which requests work.

- `wick engine status` is passive. Use `doctor`, `logs` or `socket` for diagnosis.
  A powered-down VM reports `stopped`. The doctor output distinguishes
  idle socket activation from an explicit stop.
  `wick engine logs` reads the last 100 lines of `~/.wick/wick-engine.log`
  directly, including any unfinished final line.
- After an upgrade, Wick reuses the running engine and reports a pending
  update in `wick engine doctor`. A helper whose executable was removed
  retires on idle shutdown. To switch immediately, stop workloads and run
  `wick engine restart`. Repeating `wick docker setup` preserves a matching
  context and refuses to replace one pointing elsewhere.
- `wick engine config --cpus 4 --memory 4G --idle-seconds 600` saves settings.
  Apply with `wick engine restart` after stopping workloads. Defaults are
  two CPUs, 8 GiB, 32 slots and ten minutes idle. Zero disables the timer.
  Only empty pools can stop automatically. The helper retains the socket,
  kernel and pinned project grant while idle. Each wake reads the latest
  settings and mounts the volume disk again. Stopping the engine discards
  live container state. Images, named volumes and guest-local binds survive.
- Run `python3 -B src/wick/harness/generation_binds_test.py zig-out/bin/wick`
  on Apple Silicon with registry access to verify the default managed
  kernel validates large reads, observes edits and reuses eligible mounts.
- Run `python3 -B src/wick/harness/local_binds_test.py zig-out/bin/wick`
  with a complete managed runtime and registry access. This uses a disposable
  home, checks live growth with a running container, tests bind persistence
  across pruning and restart, and measures Mac block reclamation before
  growth to isolate deletion from ext4 background inode initialization.
- `wick engine restart --project-ro "$PWD"` grants a single project root
  for that session. Use `--project-rw` only for intentional writable access.
- `wick engine autostart on` opts in to startup at the next login for Homebrew
  installs. Use `wick engine autostart off` to remove Wick's LaunchAgent.
- First build downloads the checksum-pinned BuildKit payload and creates
  a private sparse 16 GiB cache disk. Buildx connects to the local builder
  VM, which powers down independently after idle. Explicit builder choices
  retain the existing external Buildx path.
