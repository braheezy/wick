# Wick

Wick is a tool that runs containers for MacOS. It is built on top of a custom virtual machine manager, Wisp. The goal is _wickedly_ fast execution.

<benchmark speed table>

## Install

<!-- wick-compat:start -->
## Compatibility

Wick targets local development on Apple Silicon. Here’s how it compares
with Docker Compose 5.8.1.

| Check | Result |
| --- | --- |
| Compose project files | 40 matched |
| Invalid configurations | 34 rejected by both tools |
| `compose up` flags the parser accepts | 16 of 30 |

These checks don’t start containers. [See unsupported options and runtime limits](agents/COMPAT.md).
<!-- wick-compat:end -->

## Published ports

`wick run -p 80:80` and Compose `ports: ["80:80"]` publish on all IPv4
interfaces, including the LAN. Open `http://localhost` on the Mac.
For Mac-only access, use `127.0.0.1:8080:80`. macOS can deny explicit
loopback binds below port 1024.

## Bind mounts and persistent storage

The managed engine shares paths under your Mac home directory, `/Volumes`
and `/tmp` (also `/private/tmp`). Wick protects its private state and
rejects symlink traversal. Explicit `--project-ro` and `--project-rw`
sessions restrict binds to the selected project.

Other ordinary absolute paths, such as `/etc/pihole`, refer to persistent
Linux storage inside Wick. Containers using the same source see the same
data across projects and engine restarts. To inspect a directory without
creating it, run

```sh
wick run --rm --mount type=bind,src=/etc/pihole,dst=/data,readonly busybox:1.37 ls -la /data
```

Compose short syntax and `wick run -v` create missing source directories.
Use `bind.create_host_path: false` in Compose to require an existing source.
For `--mount`, opt into creation with `bind-create-src`. Neither volume
pruning nor `wick compose down -v` deletes bind data.

Named volumes and VM-local binds share a sparse ext4 filesystem. Its
default size is 32 GiB. `wick system df` reports usable space, free inodes
and Mac storage allocated to the disk. Grow a running engine with
`wick engine config --volume-disk 64G`. Choose 1–128 GiB at creation.
Existing filesystems can grow only. The backing file has a logical size of
128 GiB, so use allocated space when checking Mac disk usage.

## Architecture

I wanted to explore a very fast, yet correct, container runtime on Mac

### Comparison

## Development
