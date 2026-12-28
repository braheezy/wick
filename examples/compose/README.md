# Compose UI previews

Run from the repository root after `zig build wick-client`. These projects
are for trying the CLI by hand. They are independent of the compatibility
scores and test fixtures.

```sh
wick=./zig-out/bin/wick
simple=examples/compose/simple/compose.yaml
stack=examples/compose/stack/compose.yaml

"$wick" compose -f "$simple" plan --offline
"$wick" compose -f "$stack" plan --offline
"$wick" compose -f "$stack" plan --offline --scale worker=4 worker
"$wick" compose -f "$stack" plan --offline --format json
"$wick" compose -f "$stack" --profile demo plan --offline
```

Offline plans assume an empty engine. They read the project locally and
skip live checks for capacity, sharing grants, cached images and conflicts.
Omit `--offline` to compare against the current engine. The normal plan can
start the engine but never applies the listed actions.

The small example publishes nginx at http://127.0.0.1:8088. The larger
example runs a Redis queue, a seed job, two workers and an HTTP endpoint
on two networks. The seed job exits successfully after enqueueing work.
The optional `demo` profile builds the neighboring build-colors example.

To try live progress, logs, and a second plan against running containers,
use the following commands. The stack needs room for five containers.

```sh
"$wick" compose -f "$stack" up -d
"$wick" compose -f "$stack" ps
curl -X POST http://127.0.0.1:8089/
"$wick" compose -f "$stack" logs worker
"$wick" compose -f "$stack" plan --scale worker=1
"$wick" compose -f "$stack" down
```

The named queue volume survives `down`. Use `down -v` instead to delete it.
