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
discovery and server-specific filtering. Compose and Buildx need separate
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
