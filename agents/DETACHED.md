# Detached Wick lifecycle

Use Apple Silicon, the [pinned kernel](KERNEL.md) and the stock Docker CLI.
The probe directs Docker at a private Wick socket and creates a temporary
store. Only the Alpine variant needs Docker Hub access.

```sh
work=$(mktemp -d)
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --detached
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --detached-pull
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --detached-limits
```

- `--detached` checks a local service, concurrent wait, immediate stop, removal,
  name reuse and an independent exit code of 9.
- `--detached-pull` runs Alpine with a TERM trap. The test checks running and
  exited state, both output streams, the final shutdown line, exit zero and
  SIGKILL on a second container.
- `--detached-limits` checks rejection of port publishing, drains 256 KiB of
  stdout, verifies the first 4096 bytes and kills an auto-removed service.

## Ownership and limits

The named-socket probe runs one container at a time, two starts by default.
The smoke harness has a 120-second process alarm and a 15-second socket read
timeout between requests outside the running service. This is still a test
harness. A successful start acknowledges dispatch. Inspect and wait report
subsequent failures. State and logs live in memory until removal or teardown.

The session worker owns the Docker connections and retained state. During a
detached run it blocks on the listener, guest notifications and cancellation.
It parses one client request at a time. It can hold the CLI's pre-start waiter,
one additional running waiter and one stop or kill request. The VM owner alone
writes console commands. Shutdown interrupts the worker before releasing its
sockets and staged image.

Wick control v1 uses DET with a single run ID. The guest monitors the child,
its two pipes and the control console. Each retained output frame carries up
to 12 bytes as hex and waits for an acknowledgement. Only the first 4 KiB
across both streams are retained. The guest drains additional bytes locally.
A stop may cross an acknowledgement or natural exit. The run ID keeps a
late signal from targeting a subsequent child. Stop accepts 0 through 30
seconds, defaults to 10 and escalates TERM to KILL at the deadline. Zero
and plain kill send KILL immediately. Stop completes after observed exit.

Docker Engine API v1.52 support here covers full IDs and simple names,
unfiltered ps and ps -a, selected inspect fields, snapshot logs, wait, stop,
kill and removal after exit. Follow, log tail selection, forced removal,
and restart persistence remain outside this workflow. See [networking](NETWORK.md) for the opt-in localhost publishing checks.
