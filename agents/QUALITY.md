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
and [the Wick function limits](../wick/harness/complexity.py). Python 3 and
uvx are required. The first run can download Lizard 1.26.2 into the uv cache.

Keep functions below the safety limits of 50 cyclomatic complexity points
and 120 non-comment lines. These are upper bounds. Prefer small functions
with explicit ownership and clear error paths. Lizard estimates complexity
from tokens and can misidentify Zig declarations. Review the source when
a warning fires.

Existing exceptions are keyed by file and function. When a function
improves, lower its allowance or remove it when it meets both limits.
Investigate new violations before changing thresholds. The repository-wide
`zig build complexity` report lists warnings without enforcing the Wick
limits. It uses a local Lizard if available and otherwise uses uvx.

## Other tools

- `zig build lint` requires zlint.
- `zig build coverage` requires zig-cov. The instrumented test root is
  `src/wisp.zig`. This does not measure the separate Wick test suites.
- `zig build test --fuzz=10000` exercises Wisp fuzz tests after queue changes.
- `zig build bench -Dimage=/absolute/path/to/Image` uses Hyperfine for boot
  timing. See [benchmarks](BENCHMARKS.md) for container workloads.
