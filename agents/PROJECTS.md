# Live project binds

Use a disposable project and a trusted ARM64 image. A writable grant lets
the container change or delete host files. Keep secrets and private state
outside the project. Use a separate staging directory and image store.

## Reproduce on Apple Silicon

Build the [kernel](KERNEL.md) and install Docker CLI and Python 3. The live
tests pull Alpine and create a fresh store and project for each invocation.

```sh
work=$(mktemp -d /private/tmp/wick-project.XXXXXXXX)
mkdir "$work/stage" "$work/store" "$work/project"
for mode in --project-ro --project; do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
    -Doptimize=ReleaseSafe -- zig-out/kernel/Image "$mode" || exit 1
done
```

For manual use, start Wick in the same shell. Choose `project-ro` to cap
the grant at read-only. A writable request then fails at container creation.

```sh
echo before >"$work/project/source"
echo "$work/project"
zig build linux-smoke -Dwick=true -Dtree=true -Dfs-root="$work/stage" \
  -Doptimize=ReleaseSafe -- zig-out/kernel/Image serve \
  "project-rw=$work/project" "store=$work/store"
```

In a second shell export the printed `DOCKER_HOST` and change into the
printed project directory. Stop Wick with Ctrl-C after the runs.

```sh
docker run --rm -v "$PWD:/workspace" -w /workspace alpine ls
docker run --rm --mount "type=bind,source=$PWD,target=/workspace,readonly" \
  -w /workspace alpine cat source
```

## Boundaries

- Wick accepts one exact absolute source per session. Choose a bind or a
  [named volume](VOLUMES.md) per container. The launch record carries a
  project selector and guest target. The host path appears in Docker inspect.
- The host pins separate roots for staging and project files. Each has
  4,096 node slots, 128 cached descriptors and eight directory streams.
  The worker checks the active grant on each mutation. The guest clones
  the selected tree before chroot and attaches it through directory handles
  with device nodes, setuid and execution disabled.
- Use regular files and existing directories. Guest operations include
  create, truncate, positional writes, fsync, rename and unlink. New files
  use host mode 0600. Guest ownership is synthetic. Directory creation,
  chmod, timestamp updates, links and executable mappings are unsupported.
  Name matching within a directory follows the host filesystem.
- Path walks reject symlinks. Project lookups reject multiply linked files.
  An already open file remains pinned across replacement. Avoid moving
  private trees into the grant or linking open project files elsewhere.
- Attribute and entry leases are zero. Direct I/O avoids stale guest page
  cache data. The probe checks restored timestamps, concurrent atomic
  replacement, denied writes, traversal and reuse without a bind.

## First latency measurement

Docker CLI 29.10.2, ReleaseSafe, Linux 6.12.121-wisp, Alpine image
`sha256:ca854714302d4ae20c984954864dd1e314230ddbf2164d78300429d975f9c306`.
The script in `wick/project_test.py` transforms 64 small text inputs,
then changes one input per round. Each pass checks all content, regenerates
one output and compares the result with a clean host reference. Both paths
keep outputs in guest /tmp. Twenty warm rounds alternate order within one
VM. Elapsed time includes the Docker exec invocation and excludes the edit.

| Input location | Median ms | p95 ms |
| --- | ---: | ---: |
| Live project | 25.37 | 26.14 |
| Guest /tmp | 15.44 | 16.04 |

This synthetic workload measures end-to-end cost. Keep the raw samples
printed by the probe for subsequent comparisons. Git and compiler workflows
still need separate correctness and timing checks.
