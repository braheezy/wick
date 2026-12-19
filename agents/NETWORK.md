# Wick IPv4 integration

## Private pair network

Run the [pair probe](DETACHED.md#two-detached-services) with the pinned
kernel. The built-in `wick` network accepts named detached services with
one DNS label each (1–63 ASCII letters, digits or interior hyphens,
excluding localhost). Pair mode has no default route, external DNS, network
creation endpoint or aliases. Private communication works without libslirp.

PID 1 creates `wick0` at 10.74.0.1/22 on first use. A close-on-exec socket
carries the name from the trusted launcher and the link setup result back.
One RTM_NEWLINK creates both veth ends, attaches the outer end to the
bridge and places svc0 in the child's network namespace. Slots use
10.74.0.2 and 10.74.0.3 with stable MACs. Linux switches service traffic
inside the VM. Namespace teardown removes the veth pair.

PID 1 polls UDP port 53 alongside service control and handles at most one
512-byte datagram per turn. Each lookup reads live slots after successful
launch. Replicas share one service label. The answer rotates the first
address per group and returns as many compressed A records as fit, with
zero TTL. For larger sets the returned subset rotates. Non-A questions do
not advance the cursor. The guest stores no addresses across lookups and
excludes stopping slots. Reaping retires the name before slot reuse. Clients retaining an IP can reach a later
occupant of that slot. The live test exercises both directions on port
8080, isolated access denial and replacement under a new name.

### Publish one service

With `-Dwick-nat=true` one named service on `--network wick` can request
one explicit `-p 127.0.0.1:HOST:CONTAINER` TCP mapping. Either slot may own
it. A second publisher receives HTTP 409. The host starts libslirp for the
owner and tags queued frames with a generation shared across both slots.
PID 1 moves the virtio NIC into that service's namespace. Its eth0 has a
connected route to the forwarder at 10.73.0.1. Only svc0 carries private
traffic. Linux returns eth0 to PID 1 on namespace teardown. A fixed bridge
MAC keeps the DNS neighbor address valid when a sibling is replaced.

See the [integrated test](VOLUMES.md#two-service-check) for the invocation.

### Service VIP

For [explicit Compose VIPs](COMPOSE.md#tcp-service-vip), guest PID 1
keeps the NIC for published traffic and owns a nonblocking TCP relay.
The service name resolves to one zero-TTL A record at 10.74.3.254, reserved
outside the slot range. Private-only services need no host listener.
Published replicas share one libslirp forward until the last member exits.
Taking all members down interrupts service, including stop-first replacement.

The guest supervisor polls both listeners and up to 64 flows, each with two
sockets and two 16 KiB buffers (2 MiB total payload capacity). It stops
reading a direction until pending bytes have drained and propagates FIN
after delivery. Connect timeout is three seconds and idle timeout is 120
seconds. The relay closes new connections when all flow slots are occupied
or no replica is ready. Backend exit closes associated sockets
before slot reuse. The relay terminates TCP, so backends see the relay's
source address. There is no replay, TLS termination or HTTP routing.

## Single-service checks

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
