# Docker CLI inventory

Run from the repository root with Python 3.9 or newer.

```sh
python3 src/wick/compat/inventory.py
python3 src/wick/compat/inventory.py --command 'container ls'
```

The inventory counts a top-level name if it has a registered handler or
at least one registered descendant in `src/wick/compat/handlers.py`.
It includes delegated builds. See the parser matrices below for individual
paths, including groups with only some subcommands routed.

## Reproduce the snapshot

The source is [docker/cli v29.10.2](https://github.com/docker/cli/tree/v29.10.2).
Use Apple Silicon macOS and Go 1.26 or newer (tested with 1.27.5).
Download the archive once. Extraction checks its SHA-256 and builds offline
with vendored dependencies. Go is only needed for extraction.

```sh
curl -fL https://codeload.github.com/docker/cli/tar.gz/refs/tags/v29.10.2 -o /tmp/wick-cli-29.tgz
python3 src/wick/compat/inventory.py --archive /tmp/wick-cli-29.tgz
```

The second command checks for drift. Append `--write` to regenerate.
For upgrades review the archive digest, version references, LICENSE and
NOTICE alongside the JSON diff.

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

Compose requires Go 1.26.11 or newer and omits vendored modules. Populate
the Go module cache once using the verified archive and its go.sum.
Run these commands from the repository root.

```sh
archive=/tmp/wick-compose-581.tgz
curl -fL https://codeload.github.com/docker/compose/tar.gz/refs/tags/v5.8.1 -o "$archive"
(
  set -e
  echo "5ed75d95a0aface6495a2aefc0a46c1fb56d0889abdf0840dc02c372a2ae7430  $archive" | shasum -a 256 -c -
  cd "$(mktemp -d)"
  tar -xzf "$archive" --strip-components=1
  go build -mod=readonly ./cmd/compose
)
```

The drift check runs offline. Append `--write` to refresh the snapshot.

```sh
python3 src/wick/compat/inventory.py --compose --archive /tmp/wick-compose-581.tgz
```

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

## Unsupported commands and flags

The scanner records the canonical command path, the flag name and the
shorthand used in an invocation-local [diagnostic](../src/wick/compat/Diagnostic.zig).
The CLI writes the diagnostic to stderr and exits with status 1. Parser
errors stop before project discovery or engine startup. Known unsupported flags, unknown
spellings and missing values have distinct messages. For example,
`wick compose down --rmi all` prints

```text
error  wick compose down does not yet support --rmi.
       See wick compose down --help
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
2. In `src/wick/compat/handlers.py`, add the canonical path to DOCKER or
   COMPOSE with the space-separated names of flags the handler accepts.
   Use REDIRECT for a Docker path with equivalent behavior and arguments.
   Keep feature policy in the handler. Regenerate both tables.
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
option the target drops its mappings. Published ports use the same
loopback restriction and conflict checks as up. Options after the service
name belong to the guest command.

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
`buildx.json`, generated from Buildx v0.39.1 public leaf command help and
[Target in bake/bake.go](https://github.com/docker/buildx/blob/v0.39.1/bake/bake.go).
To refresh, install that plugin version and run the following from the Wick
root with a local checkout of the matching tag.

```sh
python3 -B src/wick/compat/buildx_snapshot.py /path/to/buildx/bake/bake.go
```

### When changing Compose

Update [field policy](../src/wick/compat/policy.py) alongside the implementation.
Add a fixture to [compare.py](../src/wick/compose/compare.py). Run against
Docker Compose 5.8.1 on PATH or set `WICK_COMPOSE_REFERENCE` to its standalone
executable. CI verifies the ARM64 release checksum before running it.

```sh
zig build wick-client
python3 -B src/wick/compat/verify.py zig-out/bin/wick --record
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
response schemas and shared definitions from Docker Engine API 1.52.
Refresh requires Ruby with YAML and JSON. Normal builds use the local snapshot.

```sh
curl -fsSL https://docs.docker.com/reference/api/engine/version/v1.52.yaml -o /tmp/wick-engine.yaml
python3 -B src/wick/compat/engine_snapshot.py /tmp/wick-engine.yaml
```

For an upstream update, review the source and snapshot diffs before
changing the pins in `engine_snapshot.py` and `catalog.py`. Review operation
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
