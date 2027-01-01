# Docker CLI inventory

Run from the repository root with Python 3.9 or newer.

```sh
python3 src/wick/compat/inventory.py
python3 src/wick/compat/inventory.py --command 'container ls'
```

The inventory counts a top-level name if it has a registered handler or
at least one registered descendant in `src/wick/compat/registrations/`.
It includes delegated builds. See the parser matrices below for individual
paths, including groups with only some subcommands routed.

## Working on compatibility

Start Docker CLI work with the [feature workflow](PLAN.md#choosing-the-next-docker-cli-feature).
Use the separate [Compose workflow](PLAN.md#choosing-the-next-compose-feature)
for Compose requests.

```sh
python3 -B src/wick/compat/inventory.py --command run
python3 -B src/wick/compat/inventory.py --compose --command run
task compat:check
```

Implement the behavior and update the reviewed handler list. Regenerate
locally, without refreshing upstream versions.

```sh
task compat:generate
git diff
task compat:check
zig build wick-quality
```

Run the relevant disposable runtime harness to verify the command reaches
the container and check cleanup. For Compose file changes, also update the
configuration parity fixtures and recorded evidence as described below.

## Docker feature work items

Prioritize the following local Docker CLI workflows. The pinned
[command reference](COMPAT.md#command-reference) and Engine inventory
supply detailed command, flag and API coverage. A feature can require more
than one pass. Close it only when the stock Docker CLI against Wick and
native Wick have verified the intended behavior.

| Feature | Remaining work and acceptance workflow |
| --- | --- |
| Container startup and shutdown | [Stop timeout policy](#container-startup-and-shutdown) covers creation, inspection and lifecycle deadlines. Remaining work includes indefinite/extended grace, restart during attachment or exec, and broader start failure recovery. |
| Health monitoring | [Health configuration](#container-health-monitoring) covers run/create, image inheritance, inspect and bounded probe execution. Remaining work includes Docker-compatible probe result history, output, elapsed timestamps and custom image shells. |
| Container networking | [Port exposure and automatic publishing](#container-port-exposure-and-publishing) covers declarations, image defaults and dynamic listeners. [DNS configuration](#container-dns-configuration) covers resolver flags and inspection. Remaining work includes private bridge custom DNS forwarding, network connect/disconnect, aliases and address allocation. Verify discovery, isolation and reconnect. |
| Image transfer and distribution | Multi-image save/load and repository-wide tag selection are implemented. Remaining work includes broader platform-aware save/load/inspect/remove and image import. Verify tags, digests, platform mismatch and round trips. |
| Resource configuration | Extend CPU, memory, PID and I/O budgets and container update. Verify effective guest limits and inspection before and after update. |
| Process and mount configuration | Cover supplementary groups, init, shared memory, tmpfs options, ulimits, security and namespace options within the managed isolation policy. Verify effective process and filesystem behavior. |
| Container inspection and observability | Extend logs configuration, streaming stats, list and inspect rendering, event coverage and template parity. Verify output in scripts and live streams. |
| Lifecycle targeting and cleanup | [Multi-container lifecycle targeting](#multi-container-lifecycle-targeting) covers ordered results and partial failures. Remaining work includes parallel native mutations, multiple wait subscribers, pruning filters and broader anonymous volume ownership. Verify side effects and partial failures. |
| Registry discovery and client configuration | Implement search and remaining context operations, test credentials, endpoint selection and global option precedence against disposable configuration. |
| Build and image publication | Track Buildx and Bake capabilities in [BUILDER.md](BUILDER.md), including registry exports, caches and multi-platform builds. |

Swarm, Windows-only controls and other [excluded features](COMPAT.md#deliberately-unsupported-features)
remain outside the local scope. Compose has its separate [roadmap](COMPOSE.md).

### Container startup and shutdown

Docker CLI 29.10.2 `cli/command/container/opts.go` sends
`Config.StopTimeout` for an explicit `--stop-timeout`. Engine API v1.52
ContainerStop and ContainerRestart select the per-request `t` override
before the stored timeout, following Moby v28.5.1 `daemon/stop.go` and
`container/container.go`. Wick defaults to ten seconds when neither is set.

Both `run` and `create`, including their container aliases, accept integer
decimal timeouts from zero through 30 seconds. Inspect reports the configured
value (null when omitted). Zero immediately escalates to SIGKILL. For a
positive timeout, the guest delivers the stored stop signal or an explicit
signal override before escalating at the deadline. Explicit stop/restart
options apply to that request and preserve the creation configuration.
Restart of a created container starts it, and an already-running start or
already-stopped stop is successful.

The managed protocol bounds timed shutdowns to 30 seconds. Docker's
indefinite wait and longer grace periods remain unsupported. In-place
restart still has the existing attachment, exec, mount and network
restrictions documented in [DETACHED.md](DETACHED.md).

Verified with Docker CLI 29.10.2 and Wick on a signed ReleaseSafe engine
using the pinned stream kernel, two vCPUs and 2 GiB. The offline ARM64
fixture accepts USR1 and ignores TERM. Both clients passed inspection,
override precedence, timing, escalation, signal handling, idempotent
start/stop and name reuse. Native attached auto-remove also passed.
A 21-second stop verified the client waits beyond the normal 20-second
response timeout.

```sh
zig build-exe src/wick/command_test.zig -target aarch64-linux -O ReleaseSmall -femit-bin=/tmp/wick-command
python3 -B src/wick/harness/docker_stop_timeout_test.py zig-out/bin/wick /tmp/wick-command
```

### Container health monitoring

Docker CLI 29.10.2 `cli/command/container/opts.go` maps the health
flags to Engine API v1.52 `HealthConfig`. Both `run` and `create`, including
container aliases, accept the shell command, interval, timeout, retries,
start period, start interval, and explicit disable. The native parser
accepts decimal and compound Go duration forms within the managed timing
budget. Configured probe durations must resolve to whole milliseconds and
be at most 24 hours. Decimal retry counts use an unsigned 16-bit budget.

The engine merges zero or omitted values from image health configuration
using Moby v28.5.1 `daemon/commit.go`. Explicit `--no-healthcheck` conflicts
with nonzero health options and disables inherited checks. Inspect retains
the effective configuration, including `Test: ["NONE"]` and timing-only
settings. Neither form schedules a probe. Active shell probes use
`/bin/sh -c` inside the container with the existing identity and namespace
policy. The guest enforces its timeout independently of container exec
and lifecycle requests. Health transitions publish container events.

Remaining work includes the Docker health result log and probe output
history, arbitrary image shell selection, and sub-millisecond timings.
Verified with Docker CLI 29.10.2 and Wick on a signed ReleaseSafe runtime
using the pinned stream kernel, two vCPUs, 2 GiB and an ARM64 Alpine image.
Both clients passed inheritance, grace, healthy/unhealthy transitions,
event replay, disable, timeout and teardown while a probe was running.
The native foreground auto-remove path also passed.

```sh
python3 -B src/wick/harness/docker_health_test.py zig-out/bin/wick
```

An optional second argument supplies an offline Docker archive tagged
`alpine:latest` instead of pulling from Docker Hub.

### Container port exposure and publishing

Both Docker CLI and Wick `run` and `create` accept `--expose` and
`--publish-all` (`-P`), including container aliases and explicit false.
Exposed ports merge image defaults, explicit declarations and published
targets, following Moby v28.5.1 `daemon/commit.go`. Exposed declarations
including ranges are limited to 64 unique ports per container. They
are metadata and do not request host listeners.

Automatic publishing creates a dynamic IPv4 wildcard binding for each
exposed TCP or UDP port without an explicit mapping. Explicit mappings
take precedence according to Moby v28.5.1 `daemon/container_operations.go`.
The existing eight-listener container and 32-listener pool budgets
apply to generated and explicit mappings together. Image metadata is
verified before listener admission, and the launch checks the same
manifest digest. Isolated networks reject automatic publication.
SCTP declarations can be inspected, but SCTP host forwarding is unsupported.

Inspect preserves `Config.ExposedPorts`, `HostConfig.PublishAllPorts` and
explicit port bindings. Running network settings distinguish unpublished
ports (null mappings) from resolved host listeners. Docker and Wick list
ports and apply expose/publish filters. Native `port` uses TCP for a bare
target number and reports missing public bindings. The runtime continues
to release dynamic listeners when a container stops.

Remaining networking work includes published-port range syntax,
IPv6, private bridge custom DNS forwarding and network attachment changes.

Verified with Docker CLI 29.10.2 and Wick on a signed ReleaseSafe
runtime using the pinned stream kernel, two vCPUs, 2 GiB and the Linux
ARM64 `python:3-alpine` image. Both clients passed image and explicit
exposure, list filters, port inspection, real TCP and UDP transfer,
fixed-port conflict rollback, dynamic reallocation after restart, and
listener release. The native attached auto-remove path also passed.

```sh
python3 -B src/wick/harness/docker_exposure_test.py zig-out/bin/wick
```

An optional second argument supplies a Docker archive tagged
`python:3-alpine` instead of pulling from Docker Hub.

### Container DNS configuration

Docker CLI 29.10.2 `cli/command/container/opts.go` and `opts/opts.go`
map repeatable `--dns`, `--dns-search`, `--dns-opt` and `--dns-option`
to Engine API v1.52 `HostConfig.Dns`, `DnsSearch` and `DnsOptions`.
Wick accepts these options on `run` and `create`, including container
aliases, and retains the requested lists in inspect across restart.
Resolver rendering follows the search and option overrides in Moby
v28.5.1 `libnetwork/internal/resolvconf/resolvconf.go`.

The managed guest writes `/etc/resolv.conf` before the container starts,
including read-only containers. The budget is three nonzero IPv4
nameservers, six search domains with 256 aggregate bytes, and 16 options
of at most 64 bytes each. A single dot suppresses a search suffix.
Invalid values, resolver directive injection, and mounts covering
`/etc` or `/etc/resolv.conf` with DNS settings are rejected before
container admission.

Default networking uses the existing virtual resolver unless custom
nameservers are specified. Isolated networking can use a loopback resolver
without gaining an outbound route. Private bridges retain the scoped
service resolver, support search and option overrides, and add `ndots:0`
when DNS settings are present and no explicit `ndots` is supplied.
Custom upstream servers on private bridges require namespace-aware
forwarding and remain unsupported. IPv6 nameservers and the broader
managed DNS protocol limitations are tracked in [NETWORK.md](NETWORK.md#managed-dns-and-outbound-traffic).

Verified with Docker CLI 29.10.2 and Wick on a signed ReleaseSafe engine
using the pinned stream kernel, two vCPUs, 2 GiB and the Linux ARM64
`python:3-alpine` image. Both clients passed inspection, restart,
read-only root filesystems, real UDP lookup via libc search suffixes,
default and isolated networking, scoped service discovery, invalid input
and mount conflict rollback. Native foreground auto-remove also passed.

```sh
python3 -B src/wick/harness/docker_dns_options_test.py zig-out/bin/wick
```

An optional second argument supplies a Docker archive tagged
`python:3-alpine` instead of pulling from Docker Hub.

### Multi-image archives

Docker CLI 29.10.2 `cli/command/image/save.go` and Engine API v1.52
ImageGetAll accept repeated image names. Moby v28.5.1
`image/tarexport/save.go` selects every tag of a bare repository.
Wick now supports both forms with native `save` and `image save`.
Aliases for the same manifest share a record, and config and layer blobs
are written once across the archive. Both load aliases validate each
record and its layers before staging the full set of tag replacements.
The existing bounded archive format and local ARM64 policy apply.

Verified with Docker CLI 29.10.2 and native Wick on a disposable signed
ReleaseSafe engine using the pinned stream kernel. Both passed repository
selection, multiple explicit names, repeated aliases, missing names,
shared layers, malformed-record rollback, repeated load, config ID
preservation and execution of both reloaded images in ARM64 containers.
The test uses two local fixture images, two vCPUs and 2 GiB.

```sh
zig build-exe src/wick/command_test.zig -target aarch64-linux -O ReleaseSmall -femit-bin=/tmp/wick-command
python3 -B src/wick/harness/image_multi_archive_test.py zig-out/bin/wick /tmp/wick-command
```

Remaining archive work includes ID-only and untagged images, explicit
platform selection, multi-platform archives and streaming large exports.

### Multi-container lifecycle targeting

Docker CLI 29.10.2 `cli/command/container/start.go`, `stop.go`,
`restart.go`, `kill.go`, `pause.go`, `unpause.go`, `rm.go` and `wait.go`
process multiple targets and retain failures for the final command status.
Wick now continues after a failed target for detached start, stop, restart,
kill, pause, unpause, remove and wait, including container aliases.
Successful names or exit codes appear in argument order. Failed targets
receive individual diagnostics and the command exits nonzero when any
operation fails. Forced removal ignores missing containers; other removal
errors remain failures. Removal also accepts surrounding slashes in names.

`wait` visits every target in argument order, keeps the connection open
until the engine responds, and prints status codes independently of the
CLI exit status. The default wait on a created container returns zero
immediately, following Moby v28.5.1 `container/state.go` (the
`WaitConditionNotRunning` condition). Attached start and checkpoint
restoration retain their single-target restriction.

The native client submits lifecycle mutations sequentially to the managed
engine. Docker's parallel mutation dispatch and additional simultaneous
wait subscribers remain open compatibility work.

```sh
python3 -B src/wick/harness/docker_lifecycle_targets_test.py zig-out/bin/wick
zig build-exe src/wick/command_test.zig -target aarch64-linux -O ReleaseSmall -femit-bin=/tmp/wick-command
python3 -B src/wick/harness/docker_lifecycle_targets_test.py zig-out/bin/wick /tmp/wick-command
```

The first invocation uses a disposable Unix socket. The second also
exercises the managed engine with an offline ARM64 image fixture.
Both passed with Docker CLI 29.10.2 and Wick on a signed ReleaseSafe
engine using the pinned stream kernel, two vCPUs and 2 GiB. The probes
covered mixed missing and conflicting targets, malformed wait replies,
forced removal, argument ordering, actual pause and resume transitions,
restart, exit status, cancelled wait slot reuse and teardown during a live
wait. The existing checkpoint and removal routing regressions also passed.

### Event streaming and replay

Both `wick events` and `wick system events` accept filters, since/until
time bounds, JSON output and field templates. The managed engine retains
256 recent container events and four live subscribers. A timed subscription
ends even if containers are silent. Time bounds support Unix seconds
with optional fractional seconds, whole-second UTC RFC3339 timestamps
and simple integer hour, minute or second durations. The default output
uses local timestamps and sorted actor attributes. Use `--format json` for
newline-delimited JSON.

Remaining event work includes full Docker date/duration syntax,
general Go templates, HTTP chunked streams from
external engines, and events for image, volume, network and other container
operations. Run the offline socket regression:

```sh
python3 -B src/wick/harness/events_filter_test.py zig-out/bin/wick
```

The offline fixture compares default output, field templates and time-bound
requests with Docker CLI 29.10.2. The engine's pure tests exercise replay
selection and expiration. The signed ReleaseSafe runtime with the pinned
stream kernel, two vCPUs and 2 GiB also passed create/start/die/destroy
replay, quiet expiration, cancellation and subsequent subscription
admission with both clients using the offline ARM64 image fixture.

```sh
python3 -B src/wick/harness/events_runtime_test.py PATH_TO_WICK PATH_TO_ARM64_FIXTURE
```

### Context listing formats

With Docker CLI 29.10.2, `context ls --format` and its `context list`
alias accept field expressions (`Name`, `Current`, `Description`,
`DockerEndpoint`, `Error`), newline-delimited JSON, and tab-separated table
templates. Wick uses its existing field renderer, so general Go template
control flow and functions outside that renderer remain unsupported.
Context listing reads local Docker configuration without starting an engine.
The offline CLI fixture checks both aliases, format errors, and current
context selection.

## Refresh upstream inventories

[The lock file](../src/wick/compat/pins.json) records the reviewed Docker CLI,
Compose CLI and reference binary, Compose schema commit, Buildx source
and reference binary (including Bake), and Engine API sources. It also
protects generated snapshots from drift.
Normal builds and reports read local files. On Apple Silicon macOS, use Python
3.9+, Go (tested with 1.27.5), Ruby, curl and Task for a full refresh.

```sh
task compat:update                 # reproduce the reviewed pins and reports
task compat:diff                   # compare working files with HEAD
task compat:diff BASE=origin/main  # review a proposed upgrade
```

The diff shows additions (+), removals (-), and changes (~) before applying
Wick's support policy. A field path is relative to its schema definition.
The refresh checks SHA-256 before extracting sources. Docker CLI and Buildx
use vendored dependencies. Compose fetches modules via the Go proxy under
`-mod=readonly`, then builds offline. Go is only needed for extraction.

### Review an upgrade

The [Monday workflow](../.github/workflows/compat.yml) checks Docker CLI tags,
Compose and Buildx stable releases, the latest change to the Compose schema,
and the published Engine API index. Dependabot handles GitHub Actions separately.
The workflow needs Actions permission to create pull requests in repository
settings. It leaves an existing draft untouched. Each draft contains only
candidate JSON inventories and pins, with no automatic merge or support changes.
If extraction fails, inspect the workflow log for changes to an upstream ABI.

1. Verify new sources, checksums, licenses and notices independently. A digest
   computed on first download is a proposal. Review it before executing code.
2. Inspect the diff. Update handlers, policy and tests where appropriate.
   New CLI paths default to unsupported. New nested fields default to
   unclassified. New top-level, service and Bake fields require classification.
3. For a Compose release, refresh the comparison evidence as described below.
4. Run `task compat:update`, `zig build wick-quality` and the relevant runtime
   tests. Commit generated changes before marking the draft ready. A PR made
   with the workflow token may need a maintainer push to trigger CI.

To reproduce discovery locally, run `python3 -B src/wick/compat/discover.py`.
Use a disposable checkout for `discover.py --write`, verify the proposed
pins, then run `python3 -B src/wick/compat/refresh.py --candidate` to compute
the new snapshot hashes. Both scripts live in `src/wick/compat/`.

### Context cloning

`wick context create NAME --from SOURCE` copies the stored context metadata
and endpoint options. An empty source selects the configured context, honoring
`DOCKER_CONTEXT` and `DOCKER_HOST`. A nonempty description replaces the copied
description. The clone is independent of its source and requires no running
engine. Contexts with stored TLS material and TLS-configured default contexts
are rejected. Wick's native engine client supports local Unix sockets.

### Docker CLI extraction

The extractor calls `newDockerCommand` in `cmd/docker/docker.go` and
`HandleGlobalFlags` in `cli/cobra.go` with empty arguments and a synthetic
HOME of `/wick-snapshot`. It records Cobra command paths before plugin
discovery and server-specific filtering. Compose (below) and Buildx need separate
sources. Built-in forwarding commands can still appear.

Flags are local declarations, including hidden flags. Inherited flags
must be resolved from persistent parent flags with local shadowing.
Defaults and implicit values are pflag strings. The latter describe flags
used without a value. See `vendor/github.com/spf13/pflag/flag.go`.
The root stops parsing at the first command. For subcommands the extractor
reads pflag's private interspersed field because it has no getter.
For example, run and exec stop at the first positional argument, preserving
option-like arguments for the container. Docker run also uses -h for
hostname. Keep these cases in parser tests.

Treat usage strings as documentation. Custom value parsers, positional
validation, dynamic defaults and handler semantics require separate review.

## Docker Compose

Inspect the checked-in Compose snapshot without Go or a running daemon.

```sh
python3 src/wick/compat/inventory.py --compose
python3 src/wick/compat/inventory.py --compose --command up
python3 src/wick/compat/inventory.py --compose --command 'bridge transformations list'
```

The snapshot in `src/wick/compat/compose/commands.json` uses the same schema
with paths rooted at `docker compose`. The extractor follows
[docker/compose v5.8.1 cmd/main.go](https://github.com/docker/compose/blob/v5.8.1/cmd/main.go)
and registers RootCommand and HooksCommand. Counts include hidden entries
such as alpha and docker-cli-plugin-hooks. The route comparison reads
`src/wick/compose/plan.zig` and accounts for watch, version, config and
pull separately in `src/wick/compose/cli.zig`. Wick's plan is an extension.

Extraction uses noninteractive input and output. For example,
[exec.go](https://github.com/docker/compose/blob/v5.8.1/cmd/compose/exec.go)
sets the no-tty default from the output terminal and accepts the legacy
no-TTY spelling via a normalization function. Only the canonical flag
appears in the snapshot. Preserve terminal detection and legacy spelling
when implementing the parser.

## Regenerate and check both command trees

Run these commands after changing either snapshot or the handler registry.
The second command also runs under `zig build wick-quality`.

```sh
python3 -B src/wick/compat/generate.py
python3 -B src/wick/compat/generate.py --check
```

Inspect the Docker and Compose flag matrices separately.

```sh
python3 -B src/wick/compat/generate.py --matrix
python3 -B src/wick/compat/generate.py --matrix --compose
```

A placement is a flag in one command scope. For example, Compose dry-run
counts at the root and again for each routed command that inherits it.
The summary excludes unrouted paths, aliases, frontend help, delegated
Buildx commands and Wick extensions. Docker and Compose have separate roots.
The matrix tracks parser acceptance of at least one form per flag. Value
constraints, combinations and end-to-end behavior require separate tests.

### Container link removal

Docker CLI 29.10.2 `container/rm.go` and Engine API v1.52 `ContainerDelete`
route `rm --link` (`-l`) as a link-only removal request. Wick forwards the
flag and keeps it independent of `--force`. The engine returns a conflict
for a primary container name and a missing endpoint for a legacy alias.
Legacy link creation is unsupported, so there are no link records to remove.
Explicit `--link=false` follows normal container removal semantics.
The [socket fixture](../src/wick/harness/docker_rm_link_test.py) compares
native and stock Docker requests. The server unit test checks preservation
of created, running and exited containers.

### Container anonymous volume removal

Docker CLI 29.10.2 `container/rm.go` sends `rm --volumes` (`-v`) as
Engine API v1.52 `ContainerDelete?v=1`. The volume flag can be combined
with `--force` and explicitly disabled. The engine removes attached local
volumes carrying the persisted anonymous label after releasing the
container. Other containers, including stopped containers, pin shared
volumes. The response waits for the guest to acknowledge deletion.
Anonymous mounts are currently allocated by native Compose. Direct Docker
run and create still require named volume sources.
The [socket regression](../src/wick/harness/docker_rm_link_test.py) checks
wire parity. The [managed-engine regression](../src/wick/harness/docker_rm_volumes_test.py)
checks actual volume retention and removal.

## Unsupported commands and flags

The scanner records the canonical command path, the flag name and the
shorthand used in an invocation-local [diagnostic](../src/wick/compat/Diagnostic.zig).
The CLI writes the diagnostic to stderr and exits with status 1. Parser
errors stop before project discovery or engine startup. Known unsupported flags, unknown
spellings and missing values have distinct messages. For example,
`wick compose config --models` prints

```text
error  wick compose config does not yet support --models.
       See wick compose config --help
```

Use shared message templates by error kind. Keep command and flag names
in the generated metadata and avoid command-specific advice.
Pass the diagnostic to new scanners with `reportTo` or `parseReporting`.
Keep flag values and guest arguments out of messages. The help hint uses
the Wick help catalog so it can fall back to a supported parent topic.

The command path stays available through Compose validation and execution.
The same renderer handles errors after parsing. It splits Zig error names
into words and recognizes the `Unsupported` prefix or suffix. Use a
descriptive feature name with that convention for unsupported syntax.
Compose can attach a service, field and zero-based list index. For example,
a short mount with an unsupported mode such as `data:/cache:bad` produces

```text
error  wick compose up does not yet support mount mode.
       At services.web.volumes[0]
       See wick compose up --help
```

An index reported during a merge refers to the source list being processed.
An index reported after merging refers to the resulting list.

## Add a handler

1. Find the canonical path and local flags with the inventory. The generator
   adds inherited persistent flags, applies local shadowing and records
   aliases on their parent. New command paths default to `NotYetSupported`.
2. Edit the command file in `src/wick/compat/registrations/{docker,compose}/`.
   Use one path component per command word, such as `docker/network/ls.json`.
   Put canonical flag names without dashes in `flags`. An empty array registers
   a command with no supported flags. For boolean options accepting explicit
   false, include the name in both `flags` and `allow_false`. For example,
   `compose/start.json` accepts `--wait=false` with this registration.

   ```json
   {"flags": ["dry-run", "wait"], "allow_false": ["wait"]}
   ```

   Docker redirects in `handlers.py` inherit the target registration. Edit
   `docker/ps.json` for both `ps` and `container ls`. Keep value and combination
   checks in the implementation. Run `task compat:generate` for tables and reports.
3. Connect the implementation to the indicated handler family. Docker
   dispatch starts in `src/wick/client.zig`. Engine calls enter
   `runtime/docker.zig`, offline registry calls enter `runtime/registry.zig`,
   and builds keep their Buildx parser. Compose dispatch enters
   `compose/cli.zig`. A new lifecycle operation also needs a plan command.
4. Add tests for values, conflicts, positional arguments and side effects.
   Run `zig build wick-quality wick-client` and
   `python3 src/wick/harness/offline_cli_test.py zig-out/bin/wick`.

The generated tables drive `compat/parser.zig`. Docker.Options(.ps) and
Compose.Options(.version) illustrate the compile-time struct API. Scalar
fields are optional. Repeated fields preserve input order. Custom pflag
types retain raw strings for handler validation. The invocation arena
owns lists and the strings borrow argv or static defaults. Use the scanner
directly for order-sensitive behavior or specialized validation.

Docker ps and images and Compose version use typed options. The Docker
adapter supplies canonical argv to existing handlers. Most Compose handlers
consume tokens directly. Unknown names and missing values return `Usage`.
Unregistered commands and flags return `NotYetSupported` before engine
startup or project discovery. The frontend handles help before validation or
dispatch. Append `--help` to a command, including its existing options and
arguments, to show the selected command’s help. An explicit `--` ends help
flag recognition.
Compose plan shares the up table. Standalone watch preserves startup
overrides, and Wick run retains its secret option.

## Context inspect formatting

`wick context inspect -f TEMPLATE` and `--format TEMPLATE` use the existing
inspection renderer for field paths and JSON expressions. Docker CLI 29.10.2
`cli/command/context/inspect.go` selects the current context when no name is
supplied and renders templates once per named context in argument order.
The special format `json` returns a compact JSON array. An empty format
uses the usual inspection output.

Formatting exposes Wick's existing context metadata. Docker's additional
TLS material and storage fields are outside this support, as are general
Go template control structures. Wick resolves nested fields from JSON,
including `{{.Metadata.Description}}` and `{{json .Metadata}}`. Docker's
context formatter has different behavior for those expressions. The offline
CLI fixture checks formatting, selection, multiple targets and errors with
a temporary Docker config.

## Run and create image policies

Docker CLI 29.10.2 `cli/command/container/create.go` defines `--pull=missing`
(default), `--pull=never` and `--pull=always` for run and create. Wick uses the
local image store for `never`, pulls on a missing-image response for `missing`,
and revalidates the registry reference before creating for `always`. An empty
policy also skips pulling, matching the reference CLI. Registry support and
credentials follow the existing pull implementation. Wick's runtime secret
option shares the same policy handling.

Run `python3 -B src/wick/harness/run_pull_policy_test.py zig-out/bin/wick`
with a signed runtime. The fixture temporarily retags Alpine as BusyBox in a
disposable home to verify cache reuse and forced refresh.

## Shared Docker create and run options

`wick create`, `wick run` and both `wick container` forms use the same
Engine API v1.52 container configuration. The client takes options before
the image. Use `--help` on any of these commands for the registered flags.
The reference is Docker CLI v29.10.2, `cli/command/container/opts.go` and
`opts/opts.go`. Wick applies its guest limits before sending resource requests.

- CPU bandwidth uses either `--cpus` or `--cpu-period` and `--cpu-quota`.
  `--cpu-shares` also accepts `-c`. The single-vCPU guest permits CPU 0
  in `--cpuset-cpus`. Real-time scheduling and NUMA placement remain unavailable.
- `--memory-reservation`, `--memory-swap`, `--memory-swappiness` and
  `--oom-score-adj` use the shared container limits. The guest has no swap.
  Swappiness accepts 0 or the default -1. A positive combined limit requires
  `--memory` and must be at least as large. The OOM killer stays enabled.
- `--init` and repeatable `--group-add` require a private managed container.
  `--ulimit NAME=SOFT[:HARD]` replaces a previous value for the same name.
  `--umask` takes octal permission bits and uses Wick's HostConfig extension.
- Use `--ipc=private`, `--userns=host` (guest), or `--cgroupns=private|host`.
  `--security-opt` accepts no-new-privileges. Named `--cap-drop` values
  and ALL use the same capability policy as Compose.
- `--device` and `--device-cgroup-rule` only describe existing guest nodes
  with rwm access at the same path under /dev (null, zero, random, urandom,
  tty). Host devices are never passed through.
- `--domainname` sets the DNS domain. Use `--link NAME:ALIAS` on private
  networks. `--sysctl` accepts reviewed network settings in a private namespace.
- `--shm-size` and `--storage-opt size=SIZE` allow up to 64 MiB each.
  Repeated `--tmpfs PATH[:OPTIONS]` mounts share a 16 MiB budget.
- `--log-driver` supports json-file, local and none. Use repeated
  `--log-opt KEY=VALUE` for bounded retention settings. Wick keeps logs in
  a session ring. Block I/O weight is accepted with a warning and discarded.

The offline comparison in `src/wick/harness/cgroup_parent_test.py` checks
create requests against Docker CLI 29.10.2 across all four command paths.
The remaining CLI gaps include Compose-specific mount inheritance, custom
MAC and link-local addressing, API socket delegation, and host UTS sharing.

## Run container ID files

Both create and run, including their container aliases, accept `--cidfile PATH`. The client
reserves the file exclusively before container creation, writes the full
container ID without a newline before attachment or start, and removes an
unwritten file if creation fails. The file persists after start failure,
container exit and automatic container removal. An empty path disables the
file, and the last flag wins. Existing files and symlinks are rejected.

Run `python3 -B src/wick/harness/run_cidfile_test.py zig-out/bin/wick`
to check create, both foreground launch paths and detached runs through a disposable
Unix-socket fixture.

## Docker environment files

`wick run`, `wick create` and `wick exec` accept repeated `--env-file FILE`
flags. Docker CLI 29.10.2 `opts/parse.go` and `pkg/kvfile/kvfile.go` define
literal line-delimited `KEY[=VALUE]` entries. Leading whitespace and comment
lines are skipped. Quotes, dollar signs, trailing spaces and inline `#`
characters are literal. A bare key in a file inherits the invoking shell
value if present. Later files override earlier files and explicit `-e` flags
win regardless of placement. An unresolved explicit bare key removes an
inherited value. File validation happens before engine startup, with the
same regular-file, UTF-8 and per-invocation input limits as Compose and the
Docker CLI's 64 KiB line limit. Wick caps inherited value expansion at 4 MiB
and process environment entries at 64.

Run `python3 -B src/wick/harness/docker_env_file_test.py zig-out/bin/wick`
with a signed runtime to compare native and stock Docker CLI behavior.

Container inspect exposes the effective configured image and creation
environment as `Config.Env`. It includes literal values and empty
assignments, reflects inherited-value removal, and remains available before
start, after stop and across restarts. Exec overrides do not change the
container configuration. Wick runtime secret variables and guest-generated
environment entries are excluded. Run
`python3 -B src/wick/harness/inspect_environment_test.py zig-out/bin/wick`
with a signed runtime to check both clients and runtime secret exclusion.

Container inspect also reports `Config.WorkingDir` from the image default
or explicit creation override. If neither specifies a directory, the field
is empty and the process starts at the guest root. Per-exec working
directory overrides do not change the stored container configuration.
Run `python3 -B src/wick/harness/inspect_workdir_test.py zig-out/bin/wick`
with a signed runtime to verify image inheritance, overrides and lifecycle
behavior.

Container inspect accepts `--size` (`-s`) and explicit false according
to Docker CLI 29.10.2. Engine API v1.52 ContainerInspect includes
`SizeRw` and `SizeRootFs` only when requested. Managed overlay roots
measure logical file and symlink bytes, deduplicating hard links per tree.
SizeRootFs adds the image tree and writable upper. Volume, bind and
other runtime mounts are excluded. A cold created container may prepare
its image tree before measuring. The bounded scan supports one million
entries per tree and a depth below 64, and concurrent writes can change
the measurement. Non-managed or discarded roots cannot be measured.
Run `python3 -B src/wick/harness/inspect_size_test.py zig-out/bin/wick`
with a signed managed runtime.

`docker container ls --size` (`-s`) and its aliases use the same scan for
selected containers after applying filters and limits. The Engine v1.52
ContainerList response includes both sizes when requested, and the CLI
renders decimal byte units in the `SIZE` column and `{{.Size}}` template.
Explicit false omits the scan. Requests for unavailable roots fail with
409 and scan failures return 500. The inspect size harness also checks
list accounting across created, running and stopped containers.
Run `python3 -B src/wick/harness/container_list_size_test.py zig-out/bin/wick`
for pinned Docker CLI routing and formatting parity on a disposable socket.

### Docker label files

Docker run and create, including their container aliases, accept repeated
`--label-file FILE` flags. They use the same literal parsing and file limits
as environment files. Bare names in label files are skipped. Explicit
`--label KEY` assigns an empty value. Later files override earlier files and
explicit labels take precedence regardless of flag placement. Container
label count, JSON size and Compose identity validation still apply.

Run `python3 -B src/wick/harness/docker_label_file_test.py zig-out/bin/wick`
with a signed runtime to compare native and stock Docker CLI behavior.

### Docker extra hosts

`wick run` and `wick create`, including their container aliases, accept
repeated `--add-host NAME:ADDRESS` or `--add-host NAME=ADDRESS` flags.
IPv4 and IPv6 literals, optional address brackets and repeated names are
supported. Inspect retains the normalized separator and supplied address
spelling. The entries are written to the container's hosts file.
`host-gateway` requires Wick's private bridge or a named bridge. The
existing 64-entry, 4 KiB hosts file budget and conflicting-mount validation
apply.

Run `python3 -B src/wick/harness/docker_add_host_test.py zig-out/bin/wick`
with a signed runtime to compare native and stock Docker CLI behavior.

### Docker restart policies

`wick run` and `wick create`, including their container aliases, accept
`--restart=no`, `--restart=always`, `--restart=unless-stopped` and
`--restart=on-failure[:COUNT]`. The final flag wins. A count of zero
means unlimited retries. Inspect reports the selected policy and actual
restart count. The native CLI uses the
[existing restart supervisor](COMPOSE.md#restart-policies), including its
backoff and explicit-stop behavior. Automatic restart requires a pool
container without auto-remove, a TTY or a synchronized workspace, and
container state lasts for the current VM session.

Run `python3 -B src/wick/harness/docker_restart_policy_test.py zig-out/bin/wick`
with a signed runtime to compare native and stock Docker CLI behavior.

### Docker attached start

`wick start -a CONTAINER` or `wick container start --attach CONTAINER`
subscribes to stdout and stderr before starting a created or stopped
container and returns the new process exit code. Add `-i` to forward
stdin when the container was created with open stdin. Either attachment
flag requires one container. Detached starts still accept multiple
container names. Attached starts use the existing foreground stream
handling, including TTY resizing, custom detach keys and non-TTY signal
forwarding. Detaching during attached start returns success.

Run `python3 -B src/wick/harness/docker_start_attach_test.py zig-out/bin/wick`
with a signed runtime to compare both Docker clients and verify failed
start recovery.

### Docker checkpoint start

Both `wick start --checkpoint NAME CONTAINER` and its container alias
forward the checkpoint name on the ContainerStart request, including
attached starts. A nonempty checkpoint requires a single container.
Detached checkpoint starts are silent on success, matching Docker CLI
29.10.2 (`cli/command/container/start.go`). An empty checkpoint uses
ordinary start semantics. Both start aliases accept `--checkpoint-dir`
as a custom engine-side storage directory. Detached checkpoint starts
forward it alongside the checkpoint name. Ordinary detached starts ignore
the directory, including when starting multiple containers. Attached
starts forward a nonempty directory even when the checkpoint name is empty.
The CLI percent-encodes both query values and does not access the directory
locally (Moby client v0.6.3, `container_start.go`).

The Wick engine has no process checkpoint restoration backend. It rejects
nonempty checkpoint requests before starting or changing the container.
The checkpoint flags are usable with a checkpoint-capable Engine API server over a
Unix socket. Run
`python3 -B src/wick/harness/docker_start_checkpoint_test.py zig-out/bin/wick`
for socket-level request and cleanup checks.

### Docker attach detach keys

`wick attach --detach-keys=ctrl-a,b CONTAINER` and its container alias
accept comma-separated single-byte keys, `DEL` and Docker control-key names.
An empty value uses Ctrl-P followed by Ctrl-Q. Up to 256 keys are accepted.
Interactive TTY attachments consume the sequence locally, restore the
terminal and report `read escape sequence` with status 1, matching Docker
CLI 29.10.2, without waiting for the container to exit.
A managed TTY with open stdin remains available for another attachment.
Running pipe containers support live output subscriptions. A detached
container started with open stdin also accepts live input. Closing a late
attachment leaves its pipe available for another client. Docker CLI clients send
`detachKeys` on ContainerAttach and filter their terminal input locally.
Direct Engine API clients must likewise perform escape detection locally.

Run `python3 -B src/wick/harness/docker_attach_detach_keys_test.py zig-out/bin/wick`
for disposable socket and PTY checks. Add `--runtime` with a signed runtime
for the native and stock Docker reattachment regression.

### Docker attach signal proxy

`wick attach` and `wick container attach` default to `--sig-proxy=true`.
On non-TTY attachments, the client forwards received signals through
Engine API v1.52 ContainerKill using the inspected container ID and signal
name, including with `--no-stdin`. Explicit `--sig-proxy=false` leaves local
signal handling in effect. TTY attachments rely on terminal input for
control characters and do not install the proxy. Docker CLI 29.10.2
`cli/command/container/attach.go` and `signals.go` define these rules.
The proxy skips CHLD, PIPE and URG. Host hardware faults and fault signals
that Darwin cannot distinguish from hardware faults terminate the client.
Failed kill requests, including signals without a Linux equivalent, do not
interrupt attachment.

Running pipe output subscriptions support the same signal proxy. Run
`python3 -B src/wick/harness/docker_attach_sig_proxy_test.py zig-out/bin/wick`
for disposable Engine API socket coverage of forwarding and exit status.

### Docker exec detach keys

`wick container exec -it --detach-keys=ctrl-a,b CONTAINER COMMAND` and
`wick exec` accept the same key grammar and default as attach. The final
flag wins. Interactive TTY exec consumes the escape sequence locally,
restores the terminal and returns status 1 with `read escape sequence`
(Docker CLI 29.10.2 `cli/command/container/exec.go` and `hijack.go`).
The job continues without an injected terminal EOF and its eventual
exit status remains available via ExecInspect. The existing limit of
one active exec per container still applies. Non-TTY input forwards the
same bytes literally. Detached starts retain their usual behavior.

Run `python3 -B src/wick/harness/docker_exec_detach_keys_test.py zig-out/bin/wick`
for socket and PTY coverage. Add `--runtime` with a signed runtime to
check native and stock Docker exec continuation in a disposable engine.

### Docker exec privileged flag

`wick container exec --privileged` and its `wick exec` alias accept the
pinned Docker CLI 29.10.2 boolean flag (`cli/command/container/exec.go`)
and forward `Privileged` in the
Engine v1.52 ExecCreate request. Explicit false and repeated flags follow
Docker's last-value-wins behavior. A configured external Engine can honor
the request. Wick's managed engine grants the four reviewed capability
additions for that command in a managed image container with private PID
and network namespaces, as described in
[Privileged exec](COMPOSE.md#privileged-exec).
Other targets reject true before staging or replacing an exec. False uses
the regular exec policy.

Run `python3 -B src/wick/harness/docker_exec_privileged_test.py zig-out/bin/wick`
for offline request routing and exit-status coverage.

## Compose resource listings and one-off runs

`wick compose config --volumes` and `--networks` print the logical keys
used by the selected services. Inactive profiles and unused declarations
are excluded. Like Compose 5.8.1 cmd/compose/config.go, both modes skip
service env file resolution. Run `python3 src/wick/compose/compare.py
zig-out/bin/wick` with Docker Compose installed to compare output offline.

Foreground `wick compose up` accepts `--timestamps` and `--no-log-prefix`.
Wick already emits monochrome log prefixes, so `--no-color` is accepted
without changing guest output.

`wick compose run --rm --build -P app` forces the startup build selection
and retains the service's configured port mappings for the one-off
container. The long spelling of `-P` is `--service-ports`. Without this
option the target drops its mappings. Repeat `-p HOST:TARGET` or
`--publish HOST:TARGET` to replace the service mappings for the one-off
container. An explicit IP and `/tcp` or `/udp` suffix are supported.
These flags are mutually exclusive with `-P`. They use the same fixed-port
limits, address validation and conflict checks as up. Options after the
service name belong to the guest command.

Run `python3 -B src/wick/harness/compose_run_publish_test.py zig-out/bin/wick`
with a signed runtime to verify explicit one-off publishing and cleanup.

One-off Compose runs also accept `--cap-add NAME` and `--cap-drop ALL`.
They merge with the service's configured capabilities using the
[supported capability set](COMPOSE.md#linux-capabilities).

Use `wick compose run --rm --no-recreate app` to keep existing dependencies
even when their service configuration or image changes. Stopped resumable
dependencies are started and missing dependencies are created. The one-off
container still uses the current service configuration. Combine with
`--no-deps` to skip dependency startup entirely.

Run `python3 -B src/wick/harness/compose_run_recreate_test.py zig-out/bin/wick`
with a signed runtime to verify dependency preservation and replacement.

## Compatibility reports

The [compatibility guide](COMPAT.md) is generated. The README uses only
the lines between its two compatibility markers. Change the inputs, then run

```sh
python3 -B src/wick/compat/report.py --write
zig build wick-compat-check
```

The offline check also runs under `wick-quality`. It checks CLI generation,
reviewed field names, snapshot digests, the comparison suite fingerprint
and both Markdown outputs. It cannot detect runtime regressions by itself.

### When changing Buildx or Bake

Update the reviewed handlers and target attributes in `src/wick/compat/policy.py`.
Exclude ignored options such as Bake's `--jobs`. The offline report uses
`buildx.json`, generated from the Buildx plugin root in `commands/root.go`
and Target in `bake/bake.go` at the same tag. Include inherited flags and
hidden commands just as for Docker and Compose. Reproduce via `task compat:update`.

### When changing Compose

Update [field policy](../src/wick/compat/policy.py) alongside the implementation.
Add a fixture to [compare.py](../src/wick/compose/compare.py). Run against
the pinned Docker Compose on PATH or set `WICK_COMPOSE_REFERENCE` to its standalone
executable. Standalone Compose requires Buildx for the build preview
comparisons. CI verifies both ARM64 releases and installs Buildx in a
temporary Docker configuration directory.

```sh
zig build wick-client
export WICK_COMPOSE_REFERENCE="$PWD/zig-out/docker-compose"
mkdir -p zig-out/compat-docker/cli-plugins
python3 -B src/wick/compat/refresh.py --reference "$WICK_COMPOSE_REFERENCE" \
  --buildx-reference zig-out/compat-docker/cli-plugins/docker-buildx
DOCKER_CONFIG="$PWD/zig-out/compat-docker" python3 -B src/wick/compat/verify.py zig-out/bin/wick --record
python3 -B src/wick/compat/report.py --write
zig build wick-compat-test
```

Review changes to the recorded fixture names, modes and output fields.
A field can appear through defaults, so its presence in matching output
alone never promotes it to runtime support. Invalid cases check rejection
and empty stdout. Separate Wick-only probes check unsupported field
diagnostics. These probes do not compare the supplied values with Docker.

### When changing the Engine inventory

The [snapshot](../src/wick/compat/engine.json) retains operations, parameters,
response schemas and shared definitions from the pinned Docker Engine API.
The extractor handles Swagger 2 and OpenAPI 3. Review operation
IDs against dispatch in the engine. Container creation has separate field
classifications because inspect can return the same schema with different
semantics. New operations default to unclassified.

### Machine-readable output

`zig build wick-compat-report` writes JSON and Markdown under `zig-out/compat`.
The JSON groups commands by CLI, Compose properties by schema location,
and Engine requests by operation ID. Field paths are JSON pointers into
the Compose schema or the normalized Engine inventory. Follow references
for shared types. Unclassified fields have no support claim. The report
keeps config comparisons separate from parser and handler inventories.

## Website CLI reference

Run `task site:cli-review` when reviewing the website or changing Wick-specific
CLI behavior. It builds a fresh client, collects help in
`zig-out/cli-review/help.md`, checks that the engine and Docker setup commands
are represented in the reference topics, and runs the offline site checks. Review
`site/reference/` and `site/manual.py` against the help and
the parser and behavior sources listed in the report. The reference covers
Wick extensions and differences. Standard Docker and Compose commands link
to upstream documentation.

## Container create and run annotations

`wick container create`, `wick create`, `wick container run` and `wick run`
accept repeated `--annotation KEY=VALUE`.
Docker CLI 29.10.2 `cli/command/container/opts.go` and `opts/opts.go`
define the map syntax, including bare keys with empty values, embedded
equals signs and last-value precedence. Engine API v1.52
`HostConfig.Annotations` retains up to 128 entries and 4096 encoded JSON bytes
per Wick container. Inspect and the Engine container list expose this metadata
throughout the slot lifecycle. Wick uses a native guest launcher, so
annotations have no runtime-specific side effects.

Run `python3 -B src/wick/harness/create_annotation_test.py zig-out/bin/wick`
for stock Docker and native CLI wire parity, including detached run. Supply
`--live` with a signed runtime to verify creation, start, inspect, exit,
foreground run with automatic removal and slot reuse on a disposable engine.

## Container create attachment streams

`wick container create` and `wick create` accept repeated `-a` or `--attach`
options selecting `stdin`, `stdout` and `stderr` case-insensitively. Docker CLI
29.10.2 `cli/command/container/opts.go` validates one stream per option and
selects both output streams by default. `-i` adds stdin and keeps it open.
Selecting stdin alone does not keep it open. Engine API v1.52 container
inspect reports the selected streams as creation metadata, independent of
later attach requests. Existing attached start and log retrieval use their
respective stream subscriptions. Wick does not implement `StdinOnce` as a
separate lifecycle policy.

Run `python3 -B src/wick/harness/create_attach_test.py zig-out/bin/wick`
for stock Docker and native CLI wire parity. Supply `--live` with a signed
runtime to verify creation, inspection, exit, logs and removal.

## Container run attachment streams

`wick container run` and `wick run` accept the same repeated stream flags as
create. Explicit selection replaces the default output subscriptions, and
`-i` also selects stdin. Explicit attachment conflicts with detached run
(Docker CLI 29.10.2 `cli/command/container/run.go`).
The Engine API v1.52 attach request subscribes to the requested streams,
while container logs retain all output. A TTY merges output into stdout.
Selecting stdin without `-i` leaves guest stdin closed. Run accepts custom
detach keys, returns success on an interactive terminal escape, and proxies
received host signals by default, including on TTY runs. Disable this with
`--sig-proxy=false`. Docker CLI 29.10.2 `cli/command/container/run.go`
and `start.go` define the command-specific behavior.

Run `python3 -B src/wick/harness/run_attach_test.py zig-out/bin/wick` for
wire parity with the pinned Docker CLI, or supply `--live` for a disposable
engine check of output, stdin, inspect, logs, exit status and removal.


## Quiet output

Docker CLI v29.10.2 and Compose v5.8.1 distinguish result output from
progress. Quiet container creation retains the ID, and quiet run retains
the guest streams and exit status. Quiet image load retains the loaded
image result, and quiet context listing omits the active-context marker.
Compose startup flags independently control build and pull progress.

Quiet image history reports the final config ID and missing ancestor IDs
from OCI history. History size reflects stored blob sizes, and earlier
configs are not individually resolved. Default non-quiet history uses
the existing JSON renderer; Docker's formatted history table and platform
selection remain open.
Copy accepts quiet mode because transfers currently have no progress UI;
explicit `--quiet=false` remains unsupported.

Run `python3 -B src/wick/harness/quiet_cli_test.py zig-out/bin/wick` for
quiet list, history, pull, load, create and detached run aliases on a
disposable socket, including formatted output and explicit false. The
Compose images fixture checks exported build IDs and quiet startup builds
against a disposable runtime. The Compose run interactive, ps dry-run,
copy archive and offline CLI fixtures cover the remaining quiet output
and argument boundaries.

## Terminal allocation flags

Docker create, exec and run share explicit `-t` / `--tty` and
`-i` / `--interactive` booleans, including false overrides. Both
container command aliases route to the same execution paths. Attached
TTY input on run and exec requires a terminal before creating resources.
Detached Docker requests and create can specify TTY without attached input.
The managed engine supplies `TERM=xterm` for TTY launches unless image or
request environment settings override or remove it. Run and Compose run
retain their existing detach-key limitations.
Compose run and exec follow their distinct v5.8.1 terminal defaults and
legacy no-TTY spellings (see [Compose commands](COMPOSE.md#inspection-and-one-off-commands)).
Docker service create/update TTY options belong to unsupported Swarm routes.
