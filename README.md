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

| Coverage | In scope | Full upstream |
| --- | ---: | ---: |
| Docker commands | 71% (89/125) | 55% (89/163) |
| Docker flags | 69% (555/810) | 49% (555/1138) |
| Compose commands | 100% (40/40) | 100% (40/40) |
| Compose flags | 100% (253/253) | 99.6% (253/254) |
| Buildx (including Bake) commands | 32% (10/31) | 32% (10/31) |
| Buildx (including Bake) flags | 17% (47/282) | 17% (47/282) |
| Compose YAML keys | 99.6% (253/254) | 76% (253/333) |
| Bake HCL/JSON target attributes | 81% (25/31) | 81% (25/31) |

The **In scope** column excludes the features listed below. **Full upstream** keeps
them in the totals. Both use pinned versions, count partial support and count flags
separately for each command.
Compose ignores the obsolete `version` key, so it receives no credit in either column.
[See supported workflows and limits](agents/COMPAT.md).

### Out of scope

Wick runs local Linux containers in a managed VM on Apple Silicon Macs.

- Docker Swarm commands (`config`, `node`, `secret`, `service`, `stack`, `swarm`) and Compose `deploy`. Local Compose configs and secrets are supported.
- Docker Model Runner, including Compose `models` and `config --models`.
- Windows CPU and I/O controls and credential specifications.
- Custom container runtimes, GPU passthrough and physical disk I/O controls, including Compose `blkio_config`.
<!-- wick-compat:end -->

## Architecture

I wanted to explore a very fast, yet correct, container runtime on Mac

### Comparison

## Development

Run `task ci` on Apple Silicon to run the same checks as GitHub Actions.
See [local checks and releases](agents/QUALITY.md#local-checks-and-releases)
for prerequisites and instructions to build, test and publish from a Mac.
