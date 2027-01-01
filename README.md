# Wick

Wick is a tool that runs containers for MacOS. It is built on top of a custom virtual machine manager, Wisp. The goal is _wickedly_ fast execution.

## Benchmarks

<!-- wick-bench:start -->
Apple M3 Pro, 2 vCPUs and 8 GiB per VM, December 28, 2026.
Wick `d620bf7` ReleaseSafe, Kiri 0.3.4 (HVF), Colima 0.10.3, Docker CLI 29.10.2.

Median latency on a warm VM, lower is better.

| Workload | Wick | Kiri | Colima |
| --- | ---: | ---: | ---: |
| Run a container | 16.65 ms | 16.10 ms | 78.77 ms |
| Exec in a container | 15.29 ms | 15.12 ms | 31.60 ms |
| API lifecycle | 1.46 ms | 2.06 ms | 57.92 ms |
| API exec | 0.44 ms | 0.54 ms | 14.18 ms |
<!-- wick-bench:end -->

[Full results, workload definitions and limitations](agents/BENCHMARKS.md#current-comparison)

## Install

<!-- wick-compat:start -->
## Compatibility

| CLI | Commands | Flags |
| --- | ---: | ---: |
| Docker | 55% (89/163) | 49% (555/1138) |
| Compose | 100% (40/40) | 99.6% (253/254) |
| Buildx (including Bake) | 32% (10/31) | 17% (47/282) |

| File format | Fields |
| --- | ---: |
| Compose YAML · all declared keys | 76% (253/333) |
| Bake HCL/JSON · target attributes | 81% (25/31) |

Counts include partial support and retain deliberately unsupported features in the totals. Flags count per command. [See what works and where support stops](agents/COMPAT.md).
<!-- wick-compat:end -->

## Architecture

I wanted to explore a very fast, yet correct, container runtime on Mac

### Comparison

## Development

Run `task ci` on Apple Silicon to run the same checks as GitHub Actions.
See [local checks and releases](agents/QUALITY.md#local-checks-and-releases)
for prerequisites and instructions to build, test and publish from a Mac.
