# Wick

Wick is a tool that runs containers for MacOS. It is built on top of a custom virtual machine manager, Wisp. The goal is _wickedly_ fast execution.

## Benchmarks

<!-- wick-bench:start -->
Apple M3 Pro, 2 vCPUs and 8 GiB per VM, December 27, 2026.
Wick `8084ecc` ReleaseSafe, Kiri 0.3.4, Colima 0.10.3, Docker CLI 29.10.2.

Median latency on a warm VM, lower is better.

| Workload | Wick | Kiri | Colima |
| --- | ---: | ---: | ---: |
| Run a container | 36.17 ms | 22.82 ms | 80.54 ms |
| Exec in a container | 17.21 ms | 18.21 ms | 34.26 ms |
| API lifecycle | 3.54 ms | 2.83 ms | 62.32 ms |
| API exec | 0.63 ms | 0.68 ms | 17.44 ms |
<!-- wick-bench:end -->

[Full results, workload definitions and limitations](agents/BENCHMARKS.md#current-comparison)

## Install

<!-- wick-compat:start -->
## Compatibility

| CLI | Commands | Flags |
| --- | ---: | ---: |
| Docker | 54% (88/163) | 21% (242/1135) |
| Compose | 35% (14/40) | 30% (77/254) |
| Buildx (including Bake) | 32% (10/31) | 15% (41/282) |

| File format | Fields |
| --- | ---: |
| Compose YAML · all declared keys | 34% (112/333) |
| Bake HCL/JSON · target attributes | 65% (20/31) |

Counts include partial support and retain deliberately unsupported features in the totals. Flags count per command. [See what works and where support stops](agents/COMPAT.md).
<!-- wick-compat:end -->

## Architecture

I wanted to explore a very fast, yet correct, container runtime on Mac

### Comparison

## Development
