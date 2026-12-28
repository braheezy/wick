# Wick

Wick is a tool that runs containers for MacOS. It is built on top of a custom virtual machine manager, Wisp. The goal is _wickedly_ fast execution.

<benchmark speed table>

## Install

<!-- wick-compat:start -->
## Compatibility

| CLI | Commands | Flags |
| --- | ---: | ---: |
| Docker | 54% (88/163) | 21% (242/1135) |
| Compose | 35% (14/40) | 30% (77/254) |
| Buildx (including Bake) | 38% (10/26) | 19% (41/218) |

| File format | Fields |
| --- | ---: |
| Compose YAML · project and service keys | 42% (44/104) |
| Bake HCL/JSON · target attributes | 65% (20/31) |

Counts include partial support. Flags count per command. [See what works and where support stops](agents/COMPAT.md).
<!-- wick-compat:end -->

## Architecture

I wanted to explore a very fast, yet correct, container runtime on Mac

### Comparison

## Development
