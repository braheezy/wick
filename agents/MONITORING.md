# Project monitoring and engine control

## Read-only monitoring

Wick's guest supervisor owns the monitoring socket. To grant monitoring
to one trusted Compose project, put `monitor=trial` immediately before
`store=/absolute/path` in the pool launch arguments. Omit it to disable
monitoring. Both the Compose planner and the engine check the project.
Any service in that project can request these mounts. The local control
socket owner already controls the entire pool and can choose project names.

For an observer in project `trial`, select any of these fixed bind pairs.

```yaml
volumes:
  - /var/run/docker.sock:/var/run/docker.sock:ro
  - /proc:/host/proc:ro
  - /sys:/host/sys:ro
  - /sys/fs/cgroup:/host/sys/fs/cgroup:ro
```

Keep ordinary project binds and named volumes off that service. Other
services can use them normally. No project export, separate host process,
snapshot files or extra executable in the image are required.

## Visibility

- These filesystems belong to the ARM64 Linux guest. The monitoring procfs
  includes aggregate guest counters such as meminfo. Process entries follow
  the container's PID namespace. [Guest-wide PID visibility](COMPOSE.md#guest-host-pid-namespace)
  requires a separate grant and explicit `pid: host`. Sysfs exposes guest devices and
  topology. Both can reveal VM-wide activity outside the project.
- The cgroup mount shows the observer's own cgroup v2 directory. Get
  per-service usage through the socket. Host cgroup namespace
  sharing and privileged containers remain unsupported.
- Read-only mounts alone cannot restrict Unix socket requests. The
  [guest listener](../src/wick/monitor/observer.zig) serves a separate
  [read-only API](../src/wick/monitor/api.zig) with no forwarding to the
  Mac. It handles ping, info, version, lists, inspect and one-shot stats.
  It denies writes, logs, process lists, event streams and unknown routes.
- Containers become visible after launch and leave on retirement. Only
  members of the granted project are included. Socket recipients exclude
  themselves from discovery. The supervisor caches identity, start time,
  image, manifest digest, limits, Compose project and service, and the
  Datadog service, env and version labels. It reads live CPU, memory and
  task counts from the selected cgroup on stats requests. No environment,
  command, mounts, secrets or other labels are exposed through the API.
- One nonblocking exchange at a time uses a one-second deadline, an 8 KiB
  request buffer and a 1 MiB response buffer. The listener starts on first
  socket mount and closes at pool shutdown. Lists are bounded to 128
  monitored members. An oversized project gets HTTP 503.

## Hardware check

```sh
work=$(mktemp -d /private/tmp/wick-monitor.XXXXXXXX)
mkdir "$work/stage"
zig build wick-monitor-test -Dwick=true -Dwick-parity=true -Dtree=true \
  -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  zig-out/kernel-stream/Image "$work/cache"
```

The [fixture](../src/wick/monitor/fixture.py) pins the ARM64 manifest digest and
verifies the layer digest for `datadog/agent:7.67.0`. Its 286,026,090-byte compressed layer
exceeds Wick's 128 MiB limit. The fixture repacks the original binary,
libraries and selected utilities. The [hardware check](../src/wick/monitor/test.py)
executes the Agent's container and docker checks with a dummy key and
networking disabled. It tests read-only guest mounts, project scope, tags,
PID count changes and removal. Discovery is asynchronous, so a check
returning zero samples gets up to five retries.

[Datadog's Linux deployment](https://docs.datadoghq.com/containers/docker/)
uses broader namespace visibility. Stock image startup, continuous
event discovery, host processes, I/O, OOM events and telemetry remain
unverified. Unsupported counters may appear as zero.

## Engine control

A writable Docker socket bind explicitly grants the service access to the
same engine API as a Mac client, including mutations across projects.
Treat all processes in that service as engine administrators. No monitor
grant is required. The special mount keeps the image initialization
capability grant disabled. Mixing it with observer mounts is rejected.

In Compose, `use_api_socket: true` requests the same writable
`/var/run/docker.sock` mount. **Only grant this to trusted services.**
Use an unquoted YAML boolean. A matching explicit writable mount is
reused. Read-only socket binds, observer mounts and conflicting mount
targets fail before create. The implicit socket does not propagate through
`volumes_from`. Setting the field to false removes the implicit grant only.
Wick forwards requests to the managed engine and does not mount the Mac's
Docker configuration or copy registry credentials into the container.

The guest supervisor creates a private Unix listener per granted slot
and pins it through the socket bind. Wick PIPE D carries a channel byte,
one of O (open), W (write), R (read), H (half-close), X (close), and up to
16 KiB of write data. The host checks the running slot and mount grant on
each frame and connects only to the primary engine socket. A b reply
returns a count, zero for EOF, or a dash to retry. Only reads return data.
There are 16 listeners and 16 concurrent clients per guest. Each client
buffers at most 16 KiB per direction. Retirement drops the listener and
clients, and host exit or restart clears the matching descriptors.

Run `python3 src/wick/harness/control_socket_test.py /path/to/wick` with
a managed runtime. It uses a temporary VM, local Portainer account and
loopback-only UI. It checks authenticated discovery, cross-project
control and socket remount after a restart.
