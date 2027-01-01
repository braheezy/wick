# Wick IPv4 integration

## Private pair network

Run the [pair probe](DETACHED.md#two-detached-services) with the pinned
kernel. The built-in `wick` network accepts named detached services with
one DNS label each (1–63 ASCII letters, digits or interior hyphens,
excluding localhost). The isolated pair probe has no default route or external DNS. Private communication works without libslirp.

[Compose](COMPOSE.md#named-default-networks-and-extra-hosts) reserves this
single bridge by effective network name. Native Compose accepts custom
keys and the optional `driver: bridge` declaration. Sharing a name shares service DNS.
To mix standalone containers and projects, reserve the bridge first with
`wick network create team-dev`. Join standalone containers with
`--network team-dev`. The gateway belongs to the Linux guest.
Created and running containers reserve their implicit bridge name and
service DNS aliases. Exited containers can resume only after reacquiring
compatible reservations. A different project can use the bridge in between.
The user-created reservation, ID and labels survive engine restarts in
the local store. The bridge supports one network per VM. A native Compose
endpoint keeps its service label. A custom container name that is also a
valid local DNS name resolves to the same slot. Service labels take
priority over custom aliases. Remove all members, including stopped containers, before running
`wick network rm team-dev`. The guest creates the data path on first use.

An attachable native Compose bridge permits manual joins by name or ID.
The engine derives its network view from created and running slots. A
manual endpoint stores bridge membership separately from service labels.
It cannot supply an identity to Compose reconciliation, project cleanup
or PID joins. A manual endpoint retains its bridge when project services
are removed and must pass network admission again on restart.

Native Compose can assign distinct aliases on up to eight bridges. In
the private setup datagram an explicit alias can start with a two-digit
hexadecimal mask and a colon. Each bit corresponds to the final bridge
order. An unprefixed alias applies to every attached bridge. Engine
admission checks the mask against membership. The guest intersects the
mask with both slots’ memberships before choosing an address.

Wick translates Compose links to Engine v1.52 `HostConfig.Links` entries
in `container:alias` form. The private setup datagram separates these
pairs from public aliases with byte 1. Byte 0 separates entries. A leading
`@` in the container-name position identifies a non-DNS container name.
The resolver selects the caller by its bridge address and applies links
only to that caller's queries, after filtering slots by network membership
and readiness. A missing target returns NXDOMAIN even if another service
advertises the same alias.

Run `python3 src/wick/harness/network_test.py zig-out/bin/wick` with Docker
Compose on PATH. It uses a disposable home and BusyBox to check formatted
inspection, restart, cross-project HTTP and DNS, and teardown.

PID 1 creates `wick0` at 10.74.0.1/22 on first use. A close-on-exec socket
carries the name from the trusted launcher and the link setup result back.
One RTM_NEWLINK creates both veth ends, attaches the outer end to the
bridge and places svc0 in the child's network namespace. Slots use
10.74.0.2 and 10.74.0.3 with stable MACs. Linux switches service traffic
inside the VM. Namespace teardown removes the veth pair.

A [Compose network sidecar](COMPOSE.md#service-network-sharing) skips
veth and interface setup. The engine pins the target container ID and
uses the pool start suffix `N<bank><slot>` to select a service. This
suffix is distinct from the host-network marker before the stream mode.
The supervisor duplicates the target pidfd. The child calls
`setns(pidfd, CLONE_NEWNET)` before root setup, leaving the supervisor
in its original namespace. A missing or stale target fails launch.
The guest uses the same pidfd for automatic retries and sends SIGKILL
to sidecar init processes when it reaps the target. See Linux 6.12.121
`kernel/nsproxy.c` and `kernel/pid.c`.

PID 1 polls UDP port 53 alongside service control and handles at most one
512-byte datagram per turn. Each lookup reads live slots after successful
launch. Replicas share one service label. The answer rotates the first
address per group and returns as many compressed A records as fit, with
zero TTL. For larger sets the returned subset rotates. Non-A questions do
not advance the cursor. The guest stores no addresses across lookups and
excludes stopping slots. Reaping retires the name before slot reuse. Clients retaining an IP can reach a later
occupant of that slot. The live test exercises both directions on port
8080, isolated access denial and replacement under a new name.

### IPv4 IPAM and transport addresses

The host lifecycle worker allocates each endpoint before committing the
container. After asynchronous image preparation it rechecks reservations
against the current slots. The launch record carries the subnet, address
and gateway across retained-root restarts. Native Compose reserves the
project's static addresses before allocating dynamic addresses. A named
Docker bridge stores its IPAM configuration in the existing network record.

For example, reserve a bridge and bind published ports to loopback by default.

```sh
wick network create --scope local --attachable --ipv4 --ipam-driver default \
  --subnet 172.27.0.0/24 --gateway 172.27.0.2 --ip-range 172.27.0.64/28 \
  --aux-address router=172.27.0.64 --aux-address db=172.27.0.72 \
  -o com.docker.network.bridge.host_binding_ipv4=127.0.0.1 lab
wick network inspect lab
```

The first automatic lease is 172.27.0.65. Static addresses can be outside
the dynamic range but must be usable in the parent subnet. Both static and
dynamic assignments skip auxiliary reservations. The bridge accepts up to
128 named addresses in 4096 bytes of encoded JSON. Names reserve addresses
without creating DNS entries. The range, reservations, attachable flag and
binding default survive Engine restart. Standalone containers can join the
local bridge even when `--attachable=false`, as with Docker local bridges.

The supported scope is local, IPAM uses the default driver and IPv4 must
stay enabled. The only bridge `--opt` (`-o`) is
`com.docker.network.bridge.host_binding_ipv4`. Use 127.0.0.1 for loopback
or 0.0.0.0 for all interfaces. This applies to `-P` and `-p` without a host
address. Explicit host addresses take priority.

The wire reference is Docker CLI v29.10.2 `cli/command/network/create.go`
and Engine API v1.52 NetworkCreate and NetworkInspect. Run
`python3 -B src/wick/harness/network_list_test.py zig-out/bin/wick` to
compare requests over a disposable socket. The managed guest test in
`src/wick/harness/ipam_test.py` covers lease allocation and restart.

Linux configures the project address on the service veth alongside its
internal transport address. The project subnet is connected in the service
namespace. PID 1 holds only the gateway /32 on the bridge, avoiding an
additional forwarded route from unrelated networks. The default route uses
the selected service gateway and a preferred source on its transport /22 for
libslirp return traffic. The internal address remains visible in the guest
and carries port relays and resolver traffic. Service DNS answers, hosts
files and inspect use the project address.

### Publish local services

With `-Dwick-nat=true`, default and `--network wick` services can publish up
to eight TCP or UDP mappings, with 32 host ports per pool. Stock Docker CLI
and Wick CLI requests use `-p HOST:TARGET` for all IPv4 interfaces or
`-p 127.0.0.1:HOST:TARGET` for Mac-only access. An empty or omitted
HostIp selects `0.0.0.0`. Explicit loopback stays local.
For an omitted or zero host port, Wick asks macOS for a candidate on the selected address
at start. libslirp binds the port after the probe closes. Retry a lost
bind race up to four total attempts. Inspect reports the active mapping
until stop. A subsequent start may pick a different port. Default-network
publishers use a separate bridge at 10.75.0.0/22 without Compose DNS.
Run `python3 src/wick/harness/ephemeral_test.py /path/to/wick` with an installed
runtime to check concurrent HTTP listeners and restart. [Native Compose](COMPOSE.md#local-tcp-and-udp-ports)
also accepts `HOST:TARGET`. Each protocol reserves its host port independently.

For UDP, libslirp forwards datagrams from the published address to an IPv4 guest
listener. Guest PID 1 uses a connected nonblocking socket per listener and
source address pair. A shared buffer preserves datagram boundaries. The
relay retains up to 64 peers across the VM, expires idle peers after two
minutes, and closes the least recently used peer at capacity. Removing a
listener retires its peers before descriptor reuse.

The private libslirp v4.9.8 adapter records up to 64 recently observed
source IP and port pairs per UDP forward. Each gets a distinct virtual
gateway port so peers using the same source port stay separate. Replies
may reach only those observed endpoints
for two minutes after receipt. General host loopback access remains disabled.
The adapter also defers fragment queue pointer arithmetic until a queue
exists in `ip_input.c`. Run `zig build wick-nat-test` and
`python3 src/wick/compose/udp_test.py` to test reply isolation and a mixed
TCP/UDP service in a disposable VM.

The first publisher starts libslirp. A single session worker submits bounded
forwarding changes to the network thread through an atomic request and
the existing wake socket. The session waits for completion on a futex.
Only the network thread changes a live stack. It removes partially added
listeners on failure and wakes the waiter on worker failure. The last
publisher stops the stack. Removing an intermediate publisher preserves
the frame generation and unrelated connections.

Guest PID 1 keeps eth0. Each host port forwards to a stable slot-specific relay port on
10.73.0.2 (20001–28000, with 20000 reserved for the service VIP), where a nonblocking relay connects to the destination slot's
private address and target port. Multiple services can use the same
target. The guest closes the slot's listeners and flows before reusing
its private address. Applications must listen on svc0 or all interfaces.
Backends see the relay as the TCP peer. Ordinary established connections
have no relay idle deadline until one side half-closes.

Run the [port regression](COMPOSE.md#local-tcp-and-udp-ports) and the
[integrated volume test](VOLUMES.md#two-service-check).

### Service VIP

The internal Engine relay can select a ready member for each new
connection. Native Compose no longer requests VIPs.
The service name resolves to one zero-TTL A record at 10.74.3.254, reserved
outside the slot range. Private-only services need no host listener.
Published replicas share one libslirp forward until the last member exits.
Taking all members down interrupts service, including stop-first replacement.

The supervisor polls all listeners and up to 64 flows across the pool, each with two
sockets and two 16 KiB buffers (2 MiB total payload capacity). It stops
reading a direction until pending bytes have drained and propagates FIN
after delivery. Connect timeout is three seconds. VIP and half-closed flows have a 120-second idle timeout. The relay closes new connections when all flow slots are occupied
or no replica is ready. Backend exit closes associated sockets
before slot reuse. The relay terminates TCP, so backends see the relay's
source address. There is no replay, TLS termination or HTTP routing.

## Building with libslirp

The managed engine and standalone builder statically link the same private
build of [libslirp v4.9.8](https://gitlab.freedesktop.org/slirp/libslirp/-/tree/73e7e5f592966de8cda3479869328c3dd7a13ef8).
Zig fetches the source pinned in build.zig.zon. The
[wrapper](../src/wick/network/slirp/library.zig) uses the same release for the
translated SlirpConfig v6 bindings and the library. Wisp and the Wick CLI
do not link libslirp. The builder uses it for its private BuildKit socket.

The Darwin adapter provides the GLib operations needed by the network path.
It uses macOS libc and libresolv. The build omits migration, guest command
execution and diagnostic string reports. The source tree stays unmodified.
The [generator](../src/wick/network/slirp/prepare.zig) checks the version
and function boundaries in src/misc.c and collects upstream file notices
in share/wick/LICENSE.libslirp.

Two alignment fixes apply to the cached C sources. Ethernet frames in
slirp.c and ncsi.c need aligned backing arrays. The IPv4 TCP pseudoheader
in tcpip.h needs four additional zero bytes so the preceding queue links
are pointer-aligned on ARM64. This preserves the wire layout. Revisit
the queue alignment before enabling guest IPv6.

Rebuild and redistribute both helpers for libslirp updates. Review the
upstream Meson source list, changes to GLib calls and each generated
source edit on every update. Run `zig build wick-nat-test` in Debug and
ReleaseSafe for port contention, rebinding, ARP, a complete TCP handshake,
stack restart and builder cleanup before and after activation.
It uses real loopback and Unix sockets without a VM. CI also checks that
the three installed binaries load only system libraries.

## Managed DNS and outbound traffic

The managed runtime normally enables IPv4 egress even without published ports.
Native Compose marks internal attachments with a mask in the container
owner record. All active members must agree on the internal flag for each
shared bridge. Internal-only slots skip NAT and default route installation,
retain the local DNS route and cannot forward to the host resolver.
The guest supervisor reads the egress decision from the shared launch
record on each DNS request, including after restarts. Mixed attachments
select a regular bridge first. The Engine validates each service's
gateway against the attached non-internal bridges. The selected lane
drives the guest default route and port relay. The DNS route stays on
the first attached lane for source address validation.
Each online container holds a reference to the NAT stack.
PID 1 routes the two /22 bridges through eth0. The libslirp adapter
resolves their next hop at 10.73.0.2. Child routes reject the opposite
bridge and the router's eth0 address before installing the default route.
Workloads lack NET_ADMIN and NET_RAW. Explicit `--network none` has only
loopback. As with any outbound access, reachable LAN and VPN destinations
are in scope for networked workloads.

Compose uses 10.74.0.1 for local service names. For explicit `dns`
entries the trusted child opens up to three connected UDP sockets
inside the service network namespace after routing is configured.
PID 1 duplicates them via pidfd_getfd during launch and sends queries
only on those connected sockets. It never opens a user-selected endpoint
in the supervisor namespace. Unreachable servers and the resolver itself
are skipped. An empty explicit socket set fails closed. A slot releases
its sockets and cancels outstanding questions before reuse.
Compose names and aliases can include dots
and underscores within the 63-byte setup limit. The resolver checks
the full question against private links and shared bridge names first.
Unknown single labels and retired private links stay local. PID 1 relays
unmatched qualified names through a connected UDP socket, checking
both the transaction and question before replying. Standalone containers
use the virtual DNS endpoint 10.73.0.3 directly. Container DNS flags can
override the standalone resolver and configure search domains and options
on private bridges. See [container DNS configuration](CLI.md#container-dns-configuration)
for verified behavior and the private bridge upstream restriction.

On the Mac, the NAT thread resolves ordinary UDP A, AAAA, TXT and SRV
queries via the system DNSServiceQueryRecord API. Wick keeps no separate
DNS cache or snapshot of upstream servers. macOS decides resolver selection
and caching. No public fallback resolver is configured. Up to 64 questions
can be pending, with a two-second host deadline and a 2.5-second bridge
deadline. The NAT worker releases pending queries when the stack stops.
This path supports one uncompressed IN question and 512-byte UDP replies.
Large responses, TCP DNS, DNSSEC validation and IPv6 transport remain
outside this implementation.

Run `python3 src/wick/harness/dns_test.py /path/to/wick postgres:alpine`
on an idle managed engine with the Alpine image cached. This opt-in check
uses nslookup and downloads Mojang's version manifest over HTTPS.

## Single-service checks

Use Apple Silicon, the [pinned kernel](KERNEL.md) and Docker CLI 29.10.2. Each run uses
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

The single-service probe accepts explicit TCP mappings such as
`-p 127.0.0.1:18080:8080`. The service must listen on the guest interface
or all guest addresses. Wildcard host addresses are rejected. The [lifecycle limits](DETACHED.md)
still apply. The tests establish functionality. No throughput comparison or
concurrent container isolation claim follows from them.

Wick translates the pinned libslirp header for its opt-in host build.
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
