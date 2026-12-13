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

## Running commands inside a service

Use the same prerequisites as above. The offline check reads a file written
by the service and verifies binary output, stderr and exit code 9. The live
check pulls Alpine, exercises working directory and environment overrides,
reads back a write from another command and checks UID and PID visibility.

```sh
work=$(mktemp -d)
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --exec
zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- zig-out/kernel/Image --exec-pull
```

Docker Engine API v1.52 ExecCreate, ExecStart and ExecInspect support one
attached non-TTY command at a time inside a detached service. Both output
streams must be attached. Stdin, privileged execution, user selection and
detached exec are unsupported. The command inherits the image environment
and working directory. Use `-e NAME=value` and `-w /absolute/path` to override
them. Exec runs as UID and GID 65534 with no new privileges.

Wick stages up to 8 KiB of request JSON in a private file with mode 0600.
A run ID and an exec serial identify the file. Each container can issue 255
serials. A new create supersedes an unstarted request. A running command
blocks another create. Completed exit codes remain inspectable until removal.
The host closes the file before signaling the guest and removes it on
completion, container exit or teardown.

A close-on-exec pipe gates startup. A guest launcher uses the service pidfd
to join mount, PID, network, IPC and UTS namespaces, then forks for PID
namespace membership. The child reads settings from the private export
before entering the existing tmpfs root. The launcher reaps the command
and the guest agent reaps the launcher.

Exec has an independent 4096-byte combined output limit. Extra output is
drained and overflow reports 125. Missing programs return 127. Closing
Docker leaves the command running without replay. Stop can interrupt the
command. The client sees the observed command status or 125 if the service
exits before the command status arrives. The live check covers these cases.
