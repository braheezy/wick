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

## Resource limits

Use the [pinned kernel](KERNEL.md) with the three cgroup v2 controllers.
The Wick image probe runs on one vCPU and 256 MiB of RAM. Example stock
CLI invocation after setting `DOCKER_HOST` to Wick's private socket:

```sh
docker run -d --name svc --memory=32m --cpus=0.5 --pids-limit=12 alpine sleep 60
docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{.HostConfig.PidsLimit}}' svc
docker exec svc true
docker stop -t 0 svc
docker rm svc
```

| Docker option | Supported positive values | Guest setting |
| --- | --- | --- |
| `--memory` | 6–128 MiB in 4 KiB increments | `memory.max` in bytes |
| `--cpus` | 0.01–1 in 0.00001 increments | `cpu.max` with a 100,000 µs period |
| `--pids-limit` | 1–4096 tasks including threads | `pids.max` |

These ranges are Wick probe policy. Omission or zero leaves the corresponding
controller unlimited within the VM. A PID limit of -1 also means unlimited.
Use the three flags above. Custom CPU periods, quotas, shares, CPU sets,
swap limits, memory reservations and cgroup parents are rejected.

PID 1 mounts cgroup v2 outside the container root. Each limited workload gets
a fresh group. The launcher joins after extraction and before dropping
privileges. Staging memory and existing tmpfs image pages remain outside the
workload budget. Exec uses Linux `clone3(CLONE_INTO_CGROUP)` so even the first
task of an exec must fit. At a full PID limit, exec returns 126. The privileged
launcher stays outside the group to reap the child. PID 1 removes the group
before reporting exit, including after setup failures. The serial probe
treats failed cleanup as a guest failure.

Run these checks from the repository root with Docker CLI 29.10.2. Only
the last needs registry access.

```sh
work=$(mktemp -d)
for mode in --resources-run --resources-failure --resources --resources-pull
do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- \
    zig-out/kernel/Image "$mode" || exit 1
done
```

The foreground checks fault in 48 MiB with and without a 16 MiB limit
and start a second container after a missing executable. The detached
fixture checks CPU throttling, rejection of excess forks and execs, and
service survival after an exec's memory exhaustion. Alpine repeats the
memory and exec checks. The [volume service](VOLUMES.md) exercises budgets
together with network publication, data persistence and clean restart.

## Image process policy

The [guest launcher](../wick/isolation.zig) applies the same restrictions
before each image command and each exec. It clears the capability bounding
and ambient sets, drops supplementary groups, switches to UID and GID
65534, clears effective, permitted and inheritable capabilities, and sets
`no_new_privs`. It installs the filter before executing the image program.
A setup error prevents execution. PID 1 and privileged setup helpers remain
outside the filter.

Wick generates a classic BPF program at compile time from the pinned Zig
ARM64 syscall enum. It checks the syscall ABI first. The allowlist covers
ordinary file, memory, process, signal, timing and networking operations.
Unlisted calls return `EPERM`. Ordinary forks and threads use legacy
`clone` with namespace and tracing flags restricted. Image calls to
`clone3` return `ENOSYS` to permit libc fallback. The exec launcher can
still place children directly in a [limited cgroup](#resource-limits)
before installing the filter. See the [Linux 6.12 seccomp documentation](https://docs.kernel.org/6.12/userspace-api/seccomp_filter.html)
and [Linux capability sets](https://man7.org/linux/man-pages/man7/capabilities.7.html).

Docker inspection reports the fixed user, capability drop and no-new-privileges
setting. The [create policy](../wick/policy.zig) accepts explicit
`--user=65534:65534 --cap-drop=ALL --security-opt=no-new-privileges`.
It rejects privileged mode, added capabilities, host PID/IPC/UTS sharing,
custom seccomp profiles, devices, additional groups and read-only root
requests. Exec rejects privileged mode and user overrides.

Run the two offline checks on the pinned kernel with the stock Docker CLI.

```sh
work=$(mktemp -d)
for mode in --policy-run --policy
do
  zig build wick-cli -Dwick=true -Dtree=true -Dfs-root="$work" -Doptimize=ReleaseSafe -- \
    zig-out/kernel/Image "$mode" || exit 1
done
```

The fixture reads kernel state after execve and checks the responses to
`unshare(0)` and `clone3`. The detached check also verifies rejection before
staging, inspection, service reuse and denial of privileged exec.
The pure tests evaluate the generated instructions against ARM64 and
mismatched ABI inputs without hypervisor access.

Use trusted images. This profile targets the verified probe workflows.
Programs needing other syscalls may fail. The kernel lacks user namespaces,
Wick shares the guest cgroup namespace, and online services use the VM's
network namespace. The policy does not cover the legacy benchmark fixtures.
