# Native Compose in Wick

`wick/compose/` contains the native planner, executor and shared engine
protocol. Configuration runs locally
without a Docker plugin, engine socket, VM or image pull. Docker Compose is the
reference implementation for differential tests.

```sh
zig build wick-client
zig-out/bin/wick compose -f - config --format json <<'YAML'
name: demo
services:
  web:
    image: alpine
    command: ["echo", "hello"]
    depends_on: [cache]
  cache:
    image: redis
YAML
```

## Verified scope

Use one YAML or JSON document via `-f FILE`, `-f -` or a standard Compose
filename in the current directory. Project name precedence is `-p`, top-level
`name`, then the project directory. Wick emits JSON by default. It also
supports `--services`, `--images` and `--quiet`. A successful check means the
configuration fits this parser's subset. It says nothing about image availability
or runtime support.

Services require an image. Supported forms include list commands and entrypoints,
literal environment mappings or KEY=VALUE lists, short dependencies, the implicit
default network and `network_mode: none`. Wick also accepts absolute working
directories, short TCP port mappings, local named volumes and short bind syntax.
Relative sources resolve against the file directory. Only a preauthorized export
can be mounted. The configuration command never grants access. The parser treats non-null scalars as
text. Use quoted strings for values subject to YAML type conversion. The parser
rejects interpolation, aliases, explicit tags, multiple documents and unsupported
fields. It has no .env loading, parent directory search or automatic overrides.
Limits are 256 KiB, 8,192 parser events, 16 levels and 128 services.

## Keeping up with upstream

1. Run `zig build check` on each change. With dependencies cached this runs
   offline. The host Zig generator checks the SHA-256 of the local
   [Compose schema](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/schema/compose-spec.json)
   and emits project and service enums into Zig's build cache. It follows
   service allOf references. New fields default to unsupported. The generator
   covers field names only. Value validation, normalization and dependency
   checks stay explicit in model.zig. The client links the parser sources from
   [libyaml 0.2.5](https://github.com/yaml/libyaml/tree/0.2.5) pinned in build.zig.zon.
2. Run `zig build wick-compose-test` on each feature and Docker Compose
   upgrade. It prints the installed version, compares complete parsed JSON,
   compares service and image lines as multisets, checks quiet output and
   requires both CLIs to reject negative cases. Add fixtures for each supported
   syntax. Docker Compose 5.8.1 matched five projects
   and six invalid inputs. Keep checking the same release when changing Wick
   to distinguish regressions from reference changes.
3. Periodically run `zig build wick-compose-drift` with network access. It
   resolves upstream HEAD, prints the immutable schema URL and digest and
   fails on any byte change. Review the JSON diff and prose changes, including
   [service semantics](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/05-services.md).
   Replace compose-spec.json from that URL, review LICENSE, update the pin
   and revision references and rerun both suites. The check never writes
   source files. Schema comparison cannot detect behavior-only changes.

## Planning and execution

Point `DOCKER_HOST` at the private socket printed by a Wick service pool.
The existing [volume probe](VOLUMES.md) describes disk preparation. To
start a session with a single authorized read-only source, use absolute paths
and empty private stage and store directories.

```sh
zig build linux-smoke -Dwick=true -Dtree=true -Dwick-volumes=true \
  -Dwick-nat=true -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  "$kernel" slots=2 "volumes=$work/working.ext4" "project-ro=$work/src" "store=$work/store"
```

In a second terminal with that socket and a Compose file, run the installed
client. `plan` previews detached startup. Both dry runs consult the engine
without pulling images or changing containers.

```sh
wick compose plan
wick compose up -d
wick compose ps
wick compose --dry-run down
wick compose down
```

[Docker's plan migration](https://github.com/docker/compose/issues/14081)
separates plan production and execution.
[Podman Compose's single-service update discussion](https://github.com/containers/podman-compose/issues/1177)
shows a drawback of binding dependent containers to particular prerequisite
IDs. Wick schedules startup in dependency order and teardown in reverse.
The guest resolves a service by its DNS name even when its container changes.
Short dependencies imply startup order only.

1. `GET /wick/compose/v1` returns the pool's capacity, inventory and capabilities.
   Add `?images=ref,ref` to request local manifest digests. Only validated single-component
   Docker Hub references are accepted. Slot metadata owns its strings.
   Container names follow `project-service-1`. List and inspect expose project,
   service and Wick's own configuration hash as Compose labels.
2. The pure planner checks the whole project against the snapshot. It hashes
   effective create settings with sorted environment entries. A running service
   with equal settings and local digest is retained. Missing pulls are deduplicated
   and run before any removal. Replacements reuse the freed slot. Wick retains
   named volumes across `down` and leaves unlisted services alone.
3. Execution uses Engine API v1.52 create, start, stop and delete. Full
   container IDs scope mutations. The snapshot advertises `parallelism`
   up to eight, defaulting to one for older servers. Consecutive independent
   create/start pairs for distinct image references run concurrently.
   A dependency within the batch, a mount, a repeated image or a keep step
   ends the batch. Mount-bearing services run individually. Each client
   thread uses a separate HTTP buffer. The printed plan remains in logical
   order. Completion order and slot assignment can vary.
4. On failure, join the entire batch before stopping and removing every
   newly created ID in reverse plan order, including failed starts.
   A lost create response can leave an owned container
   to reconcile on retry. A failed replacement after removal cannot restore
   the prior container. There is no cross-client transaction or startup health
   check. The snapshot can become stale during concurrent operations.

The [pool](DETACHED.md#configurable-service-pool) supports 1 to 1000 slots,
up to 128 distinct image bases,
one private network, one explicit 127.0.0.1 TCP
publication, one export and one mount per service. A different project cannot
join an occupied private network. Service names must be DNS labels, container
names at most 64 bytes and resolved volume names at most 24 bytes. Use an
explicit `127.0.0.1:HOST:TARGET` mapping. Wick refuses an unspecified host
address at runtime. Only the selected local tag is compared. Remote tag
updates require a separate pull. The lifecycle worker can pause during registry
requests. Managed container identity is session-local. Image and volume
stores persist when the same paths are reused.

## Hardware acceptance

Use a disposable ext4 seed prepared as in [VOLUMES.md](VOLUMES.md).
The test copies the seed, authorizes a fresh source directory and creates
its own store. It requires Docker CLI, e2fsprogs for the seed, libslirp,
a network connection for Alpine and the pinned ARM64 guest kernel.

```sh
zig build wick-compose-stack -Dwick=true -Dtree=true -Dwick-volumes=true \
  -Dwick-nat=true -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  "$kernel" "$work/empty.ext4"
```

The fixture runs a loopback HTTP relay and a private backend. It exercises
an occupied port during partial startup, repeated plans and starts, ownership
isolation, environment and entrypoint overrides, service DNS, live source
edits, denied mounts, a failed image pull with both slots full, selective
replacement, reverse teardown and persistent data. The stock Docker CLI
checks labels and IDs, reads edited files via exec and lists volumes.

Verified on Apple Silicon with ReleaseSafe, the locked Linux 6.12.121 Image
and Alpine ARM64 manifest
`sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a`.
After a signal shutdown with both services live, the listener closed.
A second VM found no live containers, used the cached image, served the
original data over HTTP and shut down cleanly. The fixture pulls the current
Alpine tag on the first boot and reports its digest for subsequent comparisons.

The pool regression runs three successive boots using `pair`, `slots=2` and
`slots=1`. The single-slot boot rejects the two-service project before creating
anything. A single service can read the persisted data, fill the available
capacity and start again with a fresh ID after removal. Docker cannot inspect
the retired ID.

Add `-Dwick-parity=true` to the stack command to run the parallel startup fixture
and four additional VMs with 4, 8, 16 and 32 slots. Each of the four fills
the pool, checks both inventory
APIs, runs exec and DNS against the last service, rejects overflow, replaces
that service, tears down the project and restarts it before signal shutdown.
Times cover the native `up -d` command through the final start response.
The image is already in the host store. The second run also reuses the
staged archive and guest lower. The fixture checks that just one read-only
archive survives replacement and teardown, that a sibling cannot see a
private file and that the replacement starts with a clean upper. Neither time measures service readiness.

Before sharing bases, one ReleaseSafe run on Apple Silicon with two vCPUs, 8 GiB, Linux
6.12.121 and the Alpine digest above produced the following times. Each
cell is a single observation, suitable for a smoke check only.

| Services | Initial up (ms) | Warm up (ms) |
| ---: | ---: | ---: |
| 4 | 133 | 6 |
| 8 | 231 | 7 |
| 16 | 432 | 10 |
| 32 | 787 | 14 |

The 32-service inventory exceeded the local socket's default 8 KiB send
buffer. Wick sizes the send buffer for large replies before writing headers
so the lifecycle worker can queue the response without blocking on the reader.

With shared bases, two runs on the same profile and Alpine digest gave the
following single observations. The initial run starts with an empty base
cache in each VM. The host store already contains the compressed blobs.

| Services | Initial up (ms), runs 1 / 2 | Warm up (ms), runs 1 / 2 |
| ---: | ---: | ---: |
| 4 | 63 / 69 | 6 / 6 |
| 8 | 70 / 71 | 7 / 7 |
| 16 | 65 / 100 | 10 / 10 |
| 32 | 109 / 80 | 19 / 15 |

The second run also verified one read-only archive throughout each pool's
lifetime and its removal at shutdown. The first-start savings reflect
repeated use of one manifest. Projects with distinct images still pay
preparation costs for each digest. The warm observations show no speedup.

### Parallel startup

The parity stack fixture also boots a 12-slot VM. Two tags for the same
digest share one preparation while a third tag references a missing
manifest. The fixture checks rollback and retry, then forces a start
failure with a busy loopback port and checks that no siblings remain.

Four-service trials use fresh local manifest digests for every create
by appending JSON whitespace to copies of the Alpine manifest. The layer
bytes and commands are identical. A dependency chain forces serial launches.
Removing those dependencies allows four concurrent launches. Each pair of
trials reverses the preceding order. After each timed command the fixture
checks idempotence, runs exec in all four services and tears them down.

ReleaseSafe, Apple Silicon, two guest vCPUs, 8 GiB, Linux 6.12.121 and
the same Alpine digest as above. Times cover the command through the last
start acknowledgement, in milliseconds.

| Four fresh manifest digests | Observations | Median |
| --- | --- | ---: |
| Dependency chain | 126, 101, 106, 113 | 109.5 |
| Independent services | 43, 37, 37, 34 | 37 |

This measures local preparation and launch scheduling. Registry downloads,
health checks and application readiness are outside the timed interval.

### Scaling benchmark

Use `wick compose --parallel 2 up -d` to limit independent create/start
pairs. Wick accepts positive limits and `-1` for the maximum available.
The session caps concurrency at eight or the configured slot count,
whichever is smaller. Pulls and teardown stay serial.

The offline benchmark uses a disposable 32-slot VM. It needs an empty
staging directory and the pinned Linux kernel. The output CSV must be a
new file. The optional final argument selects 1 to 32 rounds (default 4).

```sh
work=$(mktemp -d)
mkdir "$work/stage"
zig build wick-compose-bench -Dwick=true -Dtree=true -Dwick-parity=true \
  -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  "$kernel" "$work/scale.csv" 8
```

Each service runs a local two-layer ARM64 fixture with a 4 MiB zero-filled
file and networking disabled. Distinct manifests differ only by trailing
JSON whitespace. A shared-image control uses one manifest for all services.
After one untimed cold/warm pair, rounds alternate size order and rotate
parallelism. A cold trial requires one verified archive build per distinct
manifest. Its immediate warm restart must build none. Every trial checks
the number of retained services on a repeated up and an empty inventory
after down. The timer includes CLI process startup. The CSV records four
intervals in nanoseconds.

- `up_ns` ends at the final start response and CLI exit.
- `ready_ns` starts at the same instant and ends after observing every
  fixture's stdout marker via Engine logs. Each process checks its layer
  contents and installs a TERM handler first. This includes polling overhead.
- `keep_ns` covers a separate idempotent up.
- `down_ns` covers serial stop and removal.

#### Results on Apple M3 Pro

ReleaseSafe, 11-core M3 Pro, 18 GiB host RAM, Linux 6.12.121-wisp,
two vCPUs and 8 GiB guest RAM. [Raw CSV](compose-samples.csv) covers
eight rounds, 368 measured lifecycles and 4,848 service starts. Each cell
shows median cold up / observed readiness in milliseconds with one
distinct manifest per service.

| Services | Parallel 1 | Parallel 2 | Parallel 4 | Parallel 8 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 13.9 / 20.3 | | | |
| 2 | 24.6 / 30.4 | 15.4 / 25.5 | | |
| 4 | 44.1 / 50.7 | 26.5 / 36.0 | 17.8 / 37.5 | |
| 8 | 87.1 / 93.7 | 51.5 / 61.3 | 33.0 / 63.4 | 29.6 / 62.3 |
| 16 | 170.4 / 175.9 | 96.2 / 108.0 | 64.2 / 106.7 | 53.1 / 111.6 |
| 32 | 330.2 / 337.2 | 196.7 / 207.5 | 121.4 / 191.0 | 106.5 / 208.5 |

Wick defaults to four. At 32 services this gave the shortest time to
observe all ready markers. Eight reduced command latency by 14.9 ms,
but added 17.5 ms to observed readiness. At four-way concurrency the warm
32-service medians were 13.5 ms for up, 22.5 ms for readiness, 4.9 ms to
keep all services and 14.4 ms for down. With one shared image the cold
32-service trial took 23.2 ms for up and 34.1 ms for readiness. These
measurements exclude network setup, registry pulls and application-specific
initialization. The guest has only two vCPUs and results may change with
other CPU configurations or layer contents.

The initial matrix exposed a partial console TX frame racing a queued
start. The VM owner now checks the same readiness condition as the console
before taking a pending command. Only completed runs after this change
contribute to the table.
