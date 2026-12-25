# Docker CLI inventory

Run from the repository root with Python 3.9 or newer.

```sh
python3 src/wick/compat/inventory.py
python3 src/wick/compat/inventory.py --command 'container ls'
```

The inventory compares canonical top-level names with the Command enum in
`src/wick/runtime/docker.zig`. Review the separate build and offline branches
in `client.zig` and `runtime/docker.zig` when updating the exceptions in
`routes()`. A matching route says nothing about accepted flags, nested
commands, Engine API behavior or successful workflows.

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

## Compose parser tables

Regenerate after updating the Compose snapshot. The Wick quality gate
runs the second command to detect drift.

```sh
python3 src/wick/compat/compose/generate.py
python3 src/wick/compat/compose/generate.py --check
```

Print the flag matrix for all Compose command paths, including hidden
entries, with the following command.

```sh
python3 src/wick/compat/compose/generate.py --matrix
```

The summary counts flag placements for globals and routed commands.
For example, persistent dry-run counts separately before the command and
after each routed command. Unrouted commands list local declarations only.
A handled flag accepts at least one form in the invocation parser. The
matrix does not measure end-to-end behavior or every value and combination.
For example, config accepts JSON format and exec requires a guest command.

The generator combines local declarations and inherited persistent flags.
Its HANDLED mapping controls which options reach the handwritten handlers.
When adding a flag, update that mapping and the handler, then regenerate.
The invocation test in `src/wick/compose/cli.zig` exercises each generated
long name and shorthand with a sample value. Add behavior-specific tests
for new semantics. The scanner borrows argv and returns a typed flag ID
and a raw value. Handlers validate values and populate option structs.

Visible commands without a route and unhandled flags return
`NotYetSupported` before project discovery. Unknown names and missing
values return `Usage`. Explicit false is supported for watch --prune.
The Wick plan command shares the up table. Standalone watch preserves
selected startup overrides from up. Those extensions are excluded from
the upstream matrix.
