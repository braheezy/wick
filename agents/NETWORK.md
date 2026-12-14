# Wick IPv4 integration

Use Apple Silicon, the [pinned kernel](KERNEL.md), Docker CLI 29.10.2 and
Homebrew libslirp (tested with 4.9.8 under `/opt/homebrew`). Each run uses
a private socket and pulls ARM64 Alpine from Docker Hub. Only the egress
check additionally contacts example.com from the guest.

```sh
work=$(mktemp -d)
for check in --publish --port-conflict --egress; do
    zig build wick-cli -Dwick=true -Dtree=true -Dwick-nat=true \
        -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image "$check" || break
done
```

- `--publish` starts two successive Alpine shell services using BusyBox nc,
  verifies `docker port` and distinct HTTP 200 bodies, fetches each response
  again from `docker exec` over guest loopback, stops each with a TCP
  connection open and checks that the listener disappears.
- `--port-conflict` holds the selected port open on macOS during start.
  The failed attempt retires its ID. A second run reuses the name and port.
- `--egress` checks DNS and an outbound HTTP download. A second Alpine run
  with `--network none` must report an unreachable network.

## Scope and ownership

The default build keeps image networking isolated and needs no libslirp.
With `-Dwick-nat=true`, default-network images can reach IPv4 destinations
through the Mac, including reachable LAN hosts. Use trusted test images.
The backend sets libslirp's disable_host_loopback flag. The single active
networked image uses the dedicated VM's network namespace. An explicit
`--network none` instead gets a fresh namespace without eth0.

The probe accepts one explicit TCP mapping such as
`-p 127.0.0.1:18080:8080`. The service must listen on the guest interface
or all guest addresses. Wildcard host addresses, automatic ports, multiple
mappings and UDP publishing are rejected. The [lifecycle limits](DETACHED.md)
still apply. The tests establish functionality. No throughput comparison or
concurrent container isolation claim follows from them.

Wick translates the installed libslirp header for its opt-in host build.
The session worker creates a stack and binds the listener before reporting
start success. One network thread owns libslirp polling and cleanup. Stop
revokes the active ID, wakes and joins that thread before reporting exit.
The VM owner alone touches Virtio descriptors and interrupt state. Each
direction has 64 copied Ethernet frames tagged with the 64-bit run generation. Stale frames
are discarded. Full queues or missing RX buffers drop packets. The poll set
has 255 socket slots plus a wake descriptor. Exhaustion fails the probe.

The guest uses 10.73.0.2/24, gateway 10.73.0.1 and DNS 10.73.0.3.
Wick writes resolv.conf inside the disposable image root. The older
`-Dwick-net` replay continues to use the deterministic local peer.
