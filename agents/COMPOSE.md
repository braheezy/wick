# Native Compose in Wick

`src/wick/compose/` contains the native planner, executor and shared engine
protocol. Configuration runs locally
without a Docker plugin, engine socket, VM or image pull. Docker Compose is the
reference implementation for differential tests.

Use `wick compose cat` to see the first base file in the current directory
without loading overrides, expanding variables or validating the project.
Pass a path, `-f FILE` or `-` for standard input. Pipes and redirects receive
the original bytes, including line endings, even with `--page`.

In a terminal, service names and their `depends_on` references share an
accent. Network names appear in bold teal, environment keys in gold,
options in soft blue and comments in italic gray. Short port and mount mappings use amber for the host side and teal
for the container side. Highlighting follows indentation and works on
unfinished files. Set `NO_COLOR` to disable it. Wick pages output that exceeds
the terminal height, including wrapped lines. Use `wick compose cat -p`
(or `--page`) to force paging or `--no-page` to disable it. The default pager
is `less -R`. Set `PAGER` to a program with space-separated arguments to change it.
Wick runs the pager directly without shell expansion.

Run `wick compose up` to follow output from the selected services. Ctrl+C
or SIGTERM stops those containers in reverse dependency order. Check the
stopped containers with `wick compose ps -a`. Use `up -d` to detach or
`up --wait` to return once the services are running or healthy.
With Compose 5.8.1's `up --menu`, press `d` to detach and leave the
project running, or `w` to enable or disable the selected development
watch rules. Press Enter to redisplay the shortcuts. The menu defaults to
on for attached terminals. `COMPOSE_MENU` in the process environment or
project environment files overrides the default, and `--menu=true` or
`--menu=false` takes precedence. Wick suppresses the menu for detached,
wait, dry-run, redirected, plain and JSON modes. An explicit Wick
`--log-filter` uses the keyboard for service filtering instead.

The menu shares the foreground poll loop, so keyboard detach releases log
followers and watch resources without stopping containers. Ctrl+C retains
the ordinary graceful stop. Watch rebuilds reopen followers for the new
IDs returned by the reconciliation. The existing `up --watch` (`-w`)
watch-action output stays in place, with keyboard pause, resume and detach
available. Docker Desktop-specific links and footer positioning are outside
Wick's local terminal workflow. See Compose v5.8.1 `cmd/compose/up.go`,
`pkg/compose/up.go`, `cmd/formatter/shortcut.go`, and
`pkg/utils/stringutils.go`.
Run `python3 -B src/wick/harness/compose_menu_test.py PATH_TO_WICK` for
PTY and disposable socket coverage of menu selection, detach, terminal
restoration, a restart rule and both watch flag spellings. Add `--runtime`
with a signed runtime to verify rebuild log reattachment, ID replacement,
unchanged startup, detach, graceful shutdown and down.

Use `up --no-start` to create containers without starting them. Repeating it
keeps matching containers, including running ones. Use `start` or a normal
`up` to start the created containers. Creation skips readiness waits,
dependency health gates, foreground logs and watch. Replacements can still
stop and remove old containers. Local `up` has no confirmation prompts, so
`--yes` and `-y` require no additional action.

Use `up --attach web --attach worker` to restrict foreground logs to
those services, including every replica. The flags accept one service
name each. An explicit attachment must belong to the selected runtime
project, including dependencies. Startup still reconciles the entire
selected project. When no startup services are named, the session follows
only the attached services and returns when those followers finish.
With explicit startup service targets, Wick also follows hidden targets
internally for lifecycle observation. Ctrl+C uses the ordinary foreground
shutdown. The flag conflicts with `--detach` and `--wait`. Combining it
with `--watch` remains unsupported. With explicit startup services,
`--attach-dependencies` includes their dependency logs, and conflicts with
`--attach`. Repeat `--no-attach SERVICE` to hide service output while preserving
startup and shutdown selection. Set `attach: false` on a service to hide
its logs by default, including with `--attach-dependencies`. Explicit
`--attach SERVICE` overrides the YAML setting and `--no-attach SERVICE`
takes precedence over both. The setting leaves `compose logs` and
`compose attach` available.

`attach --dry-run` selects a running replica and then reports that interactive
attachment is unavailable in dry-run mode, even with `--no-stdin`.
Use `wick compose attach SERVICE` for a running service replica, optionally
selecting it with `--index` and overriding the terminal escape with
`--detach-keys`. The command shares Docker attach stream selection,
`--no-stdin` and `--sig-proxy`. Service `tty: true` and `stdin_open: true`
permit interactive terminal attachment. TTY services cannot use restart
policies in Wick. Compose run supports CLI terminal allocation. Live
pipe attachments support output, but cannot reopen guest stdin.
See Compose v5.8.1 `cmd/compose/up.go` and `pkg/compose/up.go`.
Run `python3 -B src/wick/harness/compose_attach_test.py PATH_TO_WICK`
for the disposable socket regression, or add `--runtime` for the signed
runtime test of reuse, replacement and teardown.

With Compose 5.8.1's `up --wait-timeout SECONDS`, a positive timeout
limits the final readiness phase across all selected replicas. The clock
starts after reconciliation and dependency gates. Probe progress does
not renew the deadline. On expiry the command fails and leaves the
started project running for inspection or a subsequent `up --wait`.
Zero and negative values retain Wick's default readiness watchdog.
The timeout has no effect without `--wait`.
Run `python3 -B src/wick/harness/compose_wait_timeout_test.py PATH_TO_WICK`
against a signed runtime to exercise expiry, reuse, replacement and teardown.

With Compose 5.8.1's `up --abort-on-container-exit`, the first selected
container to exit triggers the same graceful stop of the selected project
containers, and its exit status becomes the command status. This includes
successful jobs and exits followed by restart policy backoff. If services
are explicitly named, only those services trigger the cascade and receive
the stop, as in Compose 5.8.1. Wick matches full container IDs and replays
Engine v1.52 `die` events from the beginning
of startup, so short-lived jobs can trigger teardown after reconciliation.
The flag conflicts with `--detach` and `--wait`. Set
`--abort-on-container-exit=false` to disable the behavior.
Combining the flag with `--watch` is unsupported. Dependency gates finish
before the foreground event loop starts. Event replay is limited to the
engine's 256 recent events. Shutdown closes the foreground log followers;
remaining output is available through `compose logs`.
Run `python3 -B src/wick/harness/compose_abort_on_exit_test.py PATH_TO_WICK`
for the disposable socket regression, or add `--runtime` for the signed
runtime test of startup, reuse, selective replacement and teardown.

Compose 5.8.1's `up --abort-on-container-failure` uses the same selected
service cascade and returns the first nonzero exit status. Successful
exits leave peers running, and an entirely successful attached project
returns zero when its log followers finish. Restarts remain observable
until a failure occurs or the followers finish. This flag also accepts
`=false` and conflicts with `--abort-on-container-exit`, `--detach` and
`--wait`. Wick shares the event replay, dependency gate and watch limits
above. Add `--failure` to the abort-on-exit harness to test failure-only
cascades, successful jobs and replica selection.

`up --exit-code-from SERVICE` enables the exit cascade unless
`--abort-on-container-failure` is explicitly enabled. The selected service
must be in the resolved startup project. A peer exit still triggers the
cascade, and Wick continues reading the same Engine event subscription
through shutdown to capture the first exit of the requested service,
including a replica stopped during the cascade. The pinned Compose 5.8.1
`cmd/compose/up.go` and `pkg/compose/up.go` define flag validation and the
independent cascade and exit-status listeners. If the requested service is
outside the monitored set or has no active replicas, the cascade status is
returned. The same detach, wait, watch, replay and dependency-gate limits
apply. The disposable socket abort harness also verifies this option,
including a filtered log stream, peer-triggered shutdown and failure-only
mode. Add `--runtime --named` to exercise startup, reuse, replacement and
teardown against a signed engine.

For interactive filtering, run `wick compose up --log-filter` or
`wick compose logs -f --log-filter` in a terminal. Type `/?` to list services,
`/db` to focus on db or `/` to show all services again. Press Enter after
each command. Hidden lines stay available through a separate `logs` command
while the engine retains them.

Interactive startup shows live [Wick progress](PROGRESS.md), then switches
to service logs. Use `wick compose up --progress=plain` for action lines,
`--progress=json` for newline-delimited events or `--progress=quiet` to
hide progress. Redirected stdout defaults to plain output. The percentage tracks
the missing bytes for each image. Each cell in the bar represents a layer. A cached image skips the download bar.
On first start, the service row shows **Extracting** while the guest
applies the image. A cached download can still need extraction. Reusing
an extracted base or restarting a retained container skips this work.

Run `wick compose up -d` twice to check reuse. The summary counts running
containers that Wick kept or resumed and lists each named volume once.
**Created** means the guest created the volume during this startup.
**Connected** marks the first project container on Wick's existing bridge.
Later starts show **Reused**. Use `--progress=json` for the full list of
`network` and `volume` events when terminal space is limited. These rows
describe running containers and do not imply that health checks passed.

Native foreground startup uses the host clock for the ContainerLogs
`since` filter. The Wick extension `wick_retries=1` keeps the same follower
through policy restarts. Docker Compose 5.8.1 reconnects on each start.

Use `wick compose up -d --remove-orphans`, `wick compose run --rm
--remove-orphans SERVICE` or `wick compose down --remove-orphans` to
remove containers owned by the current project whose service has disappeared
from the merged files. Service targets and inactive profiles never narrow
the declared names used for this check. Exited one-off runs are also
reclaimed. Up and run preserve active one-off sessions. Down with removal
enabled also removes one-offs of selected services. The original service is
recorded separately from the generated one-off DNS alias. For earlier
containers without this metadata, startup conservatively preserves live
generated aliases and down retains the prior project-wide cleanup behavior.

Docker Compose v5.8.1 `cmd/compose/compose.go` resolves
`COMPOSE_REMOVE_ORPHANS` as a default. Wick reads the process environment
and local project environment files. Explicit `--remove-orphans=false`
overrides it, and the last explicit flag wins. Up and run warn about remaining
orphans unless `COMPOSE_IGNORE_ORPHANS` is true. Combining ignore and remove
is rejected for startup but accepted by down, which does not warn.
Preview the cleanup with `--dry-run` or `wick compose plan --remove-orphans`.
Wick's watch startup extension shares the up policy when it starts services.

See Compose v5.8.1 `pkg/compose/containers.go` (isOrphaned),
`pkg/compose/run.go` (startDependencies), and `pkg/compose/down.go`
(down). Compose create and kill remain unrouted. Kill's corresponding option
broadens the signal targets without deleting their containers.
Down's image removal remains limited to selected service references because
Wick does not track Compose image ownership labels. A stop or delete that
finds the specific orphan already stopped or removed is safe to retry. Disposable socket
regressions cover planned and executed orphan cleanup in
`compose_run_dry_run_test.py` and `compose_run_detach_wire_test.py` under
`src/wick/harness/`.

`wick compose version` reports the Wick release offline. Use `--short`
for the number or `--format json` for structured output. Development
builds default to build.zig.zon and bottles use the formula version.

`wick compose pull [SERVICE...]` fetches selected images,
once per distinct image string. Use `--include-deps` for dependencies,
`--ignore-buildable` to skip services with build definitions and
`--policy missing` to skip local non-latest images. Dry runs list candidates
without checking local image presence. Pull does not create containers.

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

`wick compose config --format json --output FILE` (or `-o FILE`) writes the
normalized JSON to a host file relative to the current working directory,
replacing existing content after successful configuration. Resource selectors
and `--quiet` keep their usual behavior and do not write the file. Wick also supports explicit `--format yaml`. As in Docker Compose 5.8.1,
`config --dry-run` performs normal configuration rendering and validation,
including selectors and explicit output files. Digest flags may contact the engine.

\`config --no-path-resolution\` keeps the supplied paths for supported bind
mounts, build contexts, additional contexts, watch rules, secret sources and
service env and label files. Compose 5.8.1 still rebases paths imported from
\`extends\` and \`include\` against their declaring documents. Relative service
env and label files are read from the invocation directory with this flag.
Combine it with \`--no-env-resolution\` to retain env file descriptors, while
label files are still read. Explicit \`--no-path-resolution=false\` restores
normal project-relative resolution. Runtime commands retain normal path
resolution. Unsupported Compose fields and YAML rendering limits still apply.

`wick compose config --hash '*'` prints sorted service names and SHA-256
hashes of the normalized service configuration. Supply a comma-separated
list of active service names to limit output. Profiles and environment
resolution follow the usual config rules. The selector runs offline
and ignores the output file option. Hashes follow the pinned Compose
5.8.1 format for supported configuration fields. Wick's container
replacement checks continue to use the existing runtime configuration hash.

## Startup previews

`wick compose plan` reads the engine snapshot and previews startup. The
[UI examples](../examples/compose/README.md) also work with `--offline`,
which assumes empty storage and no running containers. Offline mode still
reads project files. It cannot verify engine permissions or host availability.

Terminals show action colors, published ports and dependency barriers.
`--no-color` disables styling. Redirected text keeps the compact action list.
`--format json` writes a single versioned document regardless of color settings.
Service entries describe normalized dependencies, networks, ports, mount
targets, requested replica counts and cached image digests. Steps preserve
planner order, including replacement reasons and dependent services.
Independent actions can run in parallel. If `replan_after_pull` is true,
`pulls` lists the registry references to refresh, and `steps` stays empty
until refreshed digests are available. If `replan_after_build` is true,
`builds` lists the pending services and `steps` stays empty until the image
digests are known. The preview never includes raw create requests, environment
values, build arguments or secret contents.

## Develop and watch

Use `wick compose watch [SERVICE...]` to build and start a development
project, or `wick compose watch --no-up` to attach to existing containers.
The standalone command leaves services running on exit. Use
`wick compose up --watch` (or `-w`) for a foreground session that stops
the selected project on SIGINT or SIGTERM. It prints watch actions. A second terminal can run `wick compose logs -f`.
Preview selected rules offline with `wick compose watch --dry-run`.
Source paths must already exist. Restart watch after editing rules or ignore files.

```yaml
services:
  web:
    build: .
    develop:
      watch:
        - action: sync
          path: ./src
          target: /app/src
          initial_sync: true
          include: ["**/*.zig"]
          ignore: ["generated/"]
        - action: sync+exec
          path: ./settings.json
          target: /app/settings.json
          exec:
            command: ["/app/reload"]
            working_dir: /app
            environment: {MODE: dev}
        - action: rebuild
          path: ./build.zig.zon
```

The [Develop specification](https://docs.docker.com/reference/compose-file/develop/)
and the pinned Compose schema supply the rule model. `restart` and
`sync+restart` honor the service stop grace period. Wick batches saves for
75 ms, builds changed services before recreation, then copies data to all
running replicas before restart or exec. A rebuild takes priority over
restart and exec for the same service. Initial sync uploads matching files at
startup and after replacement without running hooks or deleting unknown files.
Hook command, user, working directory and environment use Wick's regular
noninteractive exec restrictions. Privileged hooks fail before startup.

The macOS FSEvents callback wakes the CLI through a pipe. The CLI rescans
affected rules, comparing inode, size, mtime and ctime. It applies build
context .dockerignore patterns before rule filters. Directories named .git
and symlinks are skipped. The CLI sends regular files through the bounded
archive API. A private DELETE /containers/{id}/wick-watch-file?path=...
unlinks a single regular file without traversing links. Renames appear as
deletion and creation. Empty directories and symlinks are not mirrored.
Limits are 128 rules, 65,536 directory entries and 8 MiB of file names per
rule, 40 levels of source directories and just under 16 MiB per file.
Watch scans and transfers run serially. Changes during work trigger another
batch. A failed batch is reported and the session stays available for edits.
Use `--quiet` to hide build output. Wick only prunes dangling images when
`--prune` is explicit because its prune endpoint is engine-wide.

Run `zig build wick-compose-test` to compare normalized projects and invalid
rules, then `python3 -B src/wick/harness/compose_watch_test.py zig-out/bin/wick`
with the signed runtime for all five actions, excludes, atomic saves,
deletions, hook environment, scaled services, rebuild and interruption.

## Verified scope

Use one YAML or JSON document per [Compose file](#project-overrides).
Project name precedence is `-p`, `COMPOSE_PROJECT_NAME`, the last declared
`name`, then the first file's directory name. Wick emits JSON by default. It also
supports `--services`, `--images` and `--quiet`. A successful check means the
configuration fits this parser's subset. It says nothing about image availability
or runtime support.

Services require `image`, [`build`](#building-services), or both. Supported forms include string and list commands and entrypoints,
[environment files and interpolation](#environment-files-and-interpolation),
short or long dependencies, the implicit or [named default network](#named-default-networks-and-extra-hosts) and `network_mode: none`. Wick also accepts absolute working
directories, short TCP and UDP port mappings and [short and long mounts](#service-mounts).
Relative sources resolve against the first file’s directory. The managed engine opens
requested bind sources on demand. The configuration command never grants access. The parser treats non-null scalars as
text. Use quoted strings for values subject to YAML type conversion. The parser
rejects multiple documents per file and unknown project or service keys.
After interpolation, includes and merges, each command validates the fields it uses.

- `ps`, `logs` and `exec` match the selected project and services against the
  engine snapshot. A changed `container_name` cannot hide an existing container.
- `start`, `stop`, `restart` and `down` use existing container IDs and retain
  dependency ordering and shutdown settings. `down -v` also validates mounts.
- `build` and `pull` check their image and build inputs independently of
  runtime settings. Config list flags validate the requested resource category.
- Published ports accept TCP and UDP. The protocol participates in port conflict checks.
Limits across the project are 16 files, 256 KiB and 8,192 parser events.
Nesting is limited to 16 levels and the merged project to 128 services.
The YAML scanner reads a whole file before emitting events. It has a separate
32 MiB scratch limit per file, released before parsing the next file.

Wick splits scalar `command` and `entrypoint` into arguments. Use lists for
exact argument boundaries. Empty strings and empty lists clear image defaults.
Omission or null preserves inheritance, subject to the image command being
cleared when overriding the entrypoint. Wick rejects unquoted shell operators
in scalar commands. Invoke a shell explicitly for pipelines or expansion.

```yaml
services:
  api:
    image: alpine
    entrypoint: /bin/sh -ec
    command: >-
      'echo "$$MESSAGE" && exec sleep 300'
    environment: {MESSAGE: "ready to start"}
    depends_on:
      db:
        condition: service_started
  db:
    image: alpine
    command: sleep 300
```

Both argv forms preserve `$$` for config and send a single dollar to the
container. The shell in the example expands the variable inside the guest.

## YAML fragments

Wick resolves [Compose fragments](https://docs.docker.com/reference/compose-file/fragments/)
inside each file before interpolation. Keep reusable blocks in top-level
`x-*` extensions. Scalar, sequence and mapping aliases can supply whole values.

```yaml
x-service: &service
  image: alpine
  command: sleep 300
  environment: &env
    MODE: shared
    REGION: local
services:
  worker: *service
  api:
    <<: *service
    environment:
      <<: *env
      MODE: api
```

The `<<` key accepts a mapping or a sequence of mappings. Earlier mappings
win over later ones. Explicit keys win regardless of position. Merging is
shallow, so the example also merges the nested environment to retain REGION.
Use a whole-list alias to reuse a sequence. The merge key cannot splice lists.

Anchors must be unique in a file and precede their aliases. Wick rejects
recursive references, cross-file aliases and anchored or aliased mapping keys.
Expanded values share the 16-level depth limit. Copied nodes have a separate
project budget of 32,768 nodes and 4 MiB of key and scalar bytes.

## Large project compatibility

See the [workload roadmap](PLAN.md#large-local-compose-projects). Representative
offline probes against Docker Compose 5.8.1 and Wick cover these gaps.

| Input | Current Wick behavior |
| --- | --- |
| `pid` | Private by default. [Service PID sharing](#service-pid-sharing) runs in a pool. [Guest-wide access](#guest-host-pid-namespace) requires a pool grant. |
| Service `restart` | [Automatic restart policies](#restart-policies) apply within the current VM session. |
| `networks.default.name`, `extra_hosts` | [One shared bridge and guest hosts files](#named-default-networks-and-extra-hosts). Mac loopback stays private. |
| Writable `/var/run/docker.sock:/var/run/docker.sock` | Grants access to the managed engine across projects. Can coexist with data volumes and ordinary binds. See [socket access](MONITORING.md#engine-control). |
| Read-only `/proc`, `/sys`, `/var/run/docker.sock` as bind sources | Opt in per pool with `monitor=PROJECT`. Fixed read-only binds expose [guest monitoring views](MONITORING.md) and a scoped socket. Process visibility follows the service PID namespace. |
| Guest identity and process visibility | [Guest process policy](DETACHED.md#image-process-policy) supports [non-root service users](#service-users), private PID namespaces and a restricted proc mount. |

The [application profile test](../src/wick/compose/stack.py) runs as part of
`wick-compose-stack --mounts` (pass `--mounts` before the kernel path).
A non-root web service waits for a healthy backend on a named network.
It reads a file secret, checks environment overrides and an extra host,
and serves a live project file through a loopback port. Both services
inherit a private PID namespace, user, restart policy and stop timeout
through a YAML merge. The test checks stable IDs on a second up, failed
preflight with a missing secret, selective replacement after editing a
label file, HTTP availability and clean shutdown. The regular mount suite
checks the Bake target and reuses preloaded
Alpine. The [cold application test](#cold-application-build-and-recovery)
also starts a fresh builder and checks persistence across guest boots.

## Service PID sharing

```yaml
services:
  api:
    image: alpine
    command: sleep 300
  side:
    image: alpine
    pid: service:api
    command: sleep 300
```

Wick starts the owner first. An explicit `depends_on` health condition
takes precedence over the implicit startup dependency. The owner must
have one replica, a private PID namespace and the same project identity.
Chains, completed owners and removing the dependency with `--no-deps`
are unsupported.

The services share Linux process visibility. The owner remains PID 1.
Mounts, root filesystems, network namespaces and resource accounting
stay separate. Use sharing only among mutually trusted services. Linux
permissions can allow signals and access to another process through
procfs. Choose an owner that reaps orphaned descendants.

Inspect reports `container:<full owner ID>`. A sidecar restart reuses
the original namespace. If the owner exits, Linux terminates the processes
in that namespace and Wick cancels pending sidecar retries. An owner-only
restart cannot move a running sidecar to a new namespace. Run `up -d`
again to reconcile exited services. When `up` replaces the owner, Wick
also replaces selected sidecars even if their configuration is unchanged.

The [three-slot VM test](../src/wick/compose/stack.py) compares namespace
identifiers, process entries, private roots and inspect IDs. It exercises
runtime secrets, retries, manual restart, descendant cleanup, owner
replacement and owner exit during retry backoff.

## Guest host PID namespace

Pass `pid-host=trial` immediately before `store=...` when launching a
detached pool for this example. Without a matching grant Wick rejects
selected host PID services before changing the stack. Inactive profiles
can still appear in configuration.

```yaml
name: trial
services:
  observer:
    image: alpine
    pid: host
    command: sleep 300
```

Run `wick compose exec observer ps` to see the Linux VM's processes,
including guest init, the Wick supervisor and workloads in other projects.
macOS processes are outside the VM. The grant controls admission only.
A trusted socket client can choose a project name. Processes running
under the same UID can potentially signal each other and access sensitive
procfs data. Use a separate VM for untrusted workloads.

The broader launcher option `'pid-host=*'` also admits unscoped requests
such as `docker run --rm --network none --pid=host alpine ps`. Both
grants preserve the private default for services that omit `pid`.
Neither grants privileged mode, root, or [monitoring mounts](MONITORING.md).
The independent `monitor=trial` option can appear alongside `pid-host=trial`.

In enabled pools, Docker inspect reports the guest process number in
`State.Pid` for both private and shared containers after launch. It is
zero after exit and during retry backoff. The [stack test](../src/wick/compose/stack.py)
accepts `--pid-host` before the kernel and disk arguments to check denied,
project and wildcard configurations in separate VMs.

## Linux capabilities

```yaml
services:
  app:
    image: busybox:1.37
    cap_drop: [ALL]
    cap_add: [NET_ADMIN, SYS_NICE]
    command: ["sleep", "300"]
```

Wick supports NET_ADMIN, NET_BIND_SERVICE, SYS_NICE and SYS_TIME in
`cap_add`. Only ALL is supported in `cap_drop`. Capability names are
case-insensitive and accept the CAP_ prefix. Duplicate additions are
merged. Changes participate in the service configuration hash.
One-off runs accept repeated `--cap-add NAME` and `--cap-drop ALL` flags.
The added capabilities merge with the service's configured additions, and
ALL disables implicit image initialization privileges while retaining
explicit additions. The temporary flags neither change the service
configuration nor recreate an existing service. Run
`python3 -B src/wick/harness/capabilities_test.py zig-out/bin/wick`
with a signed runtime to verify the resulting guest capability masks and
one-off cleanup.
The [guest policy](DETACHED.md#image-process-policy) requires private
PIDs, limits network administration and priority changes, and keeps
VM clock changes blocked even with SYS_TIME.

### Privileged exec

Compose exec accepts `--privileged`, including explicit true and false.
The flag grants all four reviewed capability additions to that command
in a managed image container with private PID and network namespaces.
The service identity, capability configuration and existing processes
are preserved. Explicit user overrides can request the same additions.
Wick retains its syscall filter, no-new-privileges, mount policy and
network route guard. Docker's unrestricted capability set and disabled
security profiles are unavailable. Host network and shared PID targets
reject the request. Run `src/wick/harness/capabilities_test.py` to check
the capability masks and isolation limits.

## Service users

```yaml
services:
  app:
    image: alpine
    user: "1001:1002"
    volumes: ["./src:/app:ro"]
  writer:
    image: alpine
    user: "nobody:nobody"
    volumes: ["./src:/app"]
```

`user` accepts a name or decimal UID with an optional group name or GID.
Quote numeric values. An explicit user overrides the image's `Config.User`.
When both are empty, eligible private containers start as UID and GID
zero under the [image process policy](DETACHED.md#image-process-policy).
This applies to the image entrypoint or, if absent, its unmodified default
command. Overriding a CMD-only image's command disables this grant.
Other launches use 65534 for both IDs. A bare UID uses its
image account's primary GID. For an unlisted UID, Wick uses the same number
as the GID to avoid inheriting group zero. Specify both IDs for portability.

The [guest launcher](../src/wick/container/identity.zig) reads regular `/etc/passwd` and
`/etc/group` files from the image before mounting project files. Each file
is limited to 64 KiB. The user specification is limited to 127 bytes. Explicit service user settings
reject UID zero. A private PID namespace permits primary group zero from the image account
or an explicit group zero (e.g. `1000:0` or `1000:root`). This grants group permissions on files
accessible to the container. Shared PID modes still reject group zero, as do named aliases for GID zero. Unknown accounts fail during guest setup with
exit 126. Probes and restarts reuse the resolved service IDs.

Wick reads numeric ustar directory owners from image layers. Some images
prepare a working directory for an entrypoint that unpacks files and restores
their permissions. With the default 65534 identity and a writable root,
[the launcher](../src/wick/guest/workdir.zig) transfers a non-root-owned
`01777` working directory and matching same-owner subdirectories to that
identity. It does so once on the private root before mounting volumes.
For an image-defined `WORKDIR` owned by 0:0 with mode `0755`, the same
fallback identity takes ownership of the working directory alone. This
lets applications create files such as SQLite databases. Existing files
and subdirectories keep their owners. This rule skips the filesystem
root, user-supplied working directories, explicit users and read-only
root filesystems. Neither rule follows links or changes bind mounts.

Docker and Compose exec accept `-u USER[:GROUP]` or `--user`. Named accounts
resolve against a snapshot taken before the first service command. Changes
to account files during the service lifetime do not affect exec resolution.
Explicit `root` or `0` selects UID and GID zero for that command only.
Wick denies zero IDs for containers joining another service's PID namespace
or the guest host PID namespace. Exec still clears all capabilities and
supplementary groups and applies no-new-privileges and seccomp. UID zero
can modify root-owned files where owner permissions allow it.

Wick exposes live project files and new volume roots as owned by 65534.
Selecting a user does not change their ownership or map a Mac account.
Use a writable export for the writer above. Read-only mounts remain protected
even when another service with the same UID has a writable view.

## Official Docker Compose on Wick

The [live stack test](../src/wick/compose/stack.py) also runs Docker Compose
5.8.1 directly against a disposable Wick pool. Pass `--docker-compose`
before the kernel and seed disk to `wick-compose-stack`. This path uses
Docker Engine API v1.52. The plugin supplies labels and reconciles its
services. Native `wick compose ps` also lists services whose validated
Docker Compose labels and canonical names match the project. Labels alone
never grant native reconciliation, log or exec access.

Verified detached startup, unchanged reconciliation, ps, ls, logs,
`exec -T --interactive=false`, restart, stop and down. A separate pair
of Alpine services exercised the [network API](../src/wick/network/ComposeNetwork.zig)
using both the generated project name and `networks.default.name`.
The client reached the server by service name and the Mac reached the
published TCP port on loopback. Inspect reports the same network ID and
guest IPv4 address on the container and network.

[Named volumes](VOLUMES.md#official-docker-compose-volumes) support
project labels, explicit names, read-only sharing and external volumes.
The two-VM fixture verifies persistence and removal with `down -v`.
The 24-byte limit applies to the final volume name including the project
prefix. Use an explicit short volume name when necessary.

### Service replacement

Verified Docker Compose 5.8.1 `up -d` after an environment change and
`up -d --force-recreate` with a published TCP port and named volumes.
The plugin first creates `<old short ID>_<project>-<service>-<number>`.
Wick checks the old ID and name against a Compose service in the pool.
The pending container can reserve the old ports but cannot start. After
the plugin removes the old container, Engine v1.52 ContainerRename accepts
only the final name from the validated Compose labels. Arbitrary Docker
renames remain unsupported.

Allow a spare slot per concurrent replacement and 13 bytes for the temporary
prefix within the 64-byte name limit. A rejected create leaves the original
service running. Once the plugin removes it, a failed start cannot restore
its writable filesystem. Keep persistent data in named volumes.

### Bridge limits

One Docker Compose default bridge can reserve the pool. Remove all its
containers, including stopped containers, before removing the network.
Use `docker compose down` to release both. A conflicting bridge or raw
`wick` attachment fails while the reservation exists. Services using
`network_mode: none` can still run. The bridge supports service-name DNS
only. Additional aliases, custom IPAM, IPv6 and multiple networks remain
unsupported. Native Compose coverage below is independent.

## IPv4 address management

A single Compose bridge accepts one IPv4 subnet with the default IPAM
driver. Set a static address on a service or let Wick choose an unused one.

```yaml
services:
  proxy:
    image: busybox:1.37
    command: ["sleep", "300"]
    networks:
      dns-net:
        ipv4_address: 172.20.0.2
  client:
    image: busybox:1.37
    command: ["sleep", "300"]
    networks: [dns-net]
networks:
  dns-net:
    ipam:
      config:
        - subnet: 172.20.0.0/24
          gateway: 172.20.0.1
```

The gateway defaults to the first usable address. The allocator excludes the
network, gateway, broadcast, static requests and existing allocations.
A stopped container retains its address until removal. Remove the project
before changing the subnet. IPv4 prefixes /8 through /30 are supported.
Wick rejects loopback, its internal routing range, multicast and reserved
high addresses. Multiple subnets, custom IPAM drivers, IP ranges, auxiliary
addresses and multiple bridges with IPAM remain unsupported.

For a persistent user-created bridge use `wick network create --subnet
172.20.0.0/24 --gateway 172.20.0.1 lab`, then `wick run --rm --name demo
--network lab --ip 172.20.0.2 busybox:1.37 ip addr`. Inspect addresses with
`wick network inspect lab` and remove the unused bridge with `wick network rm lab`.
The disposable test is `python3 src/wick/harness/ipam_test.py /opt/homebrew/bin/wick`.

## Named default networks and extra hosts

```yaml
services:
  api:
    image: alpine
    networks: [backend]
    extra_hosts:
      dev.test: "192.0.2.8"
      gateway.test: host-gateway
  db:
    image: alpine
    networks: {backend: {}}
networks:
  backend:
    driver: bridge
    name: team.local
```

Services can join a named bridge with list or mapping syntax. Without
`name`, the example uses `<project>_backend`. The driver defaults to
`bridge`. An explicit name is literal and case sensitive, with up to 128
ASCII letters, digits, dots, underscores or hyphens and an alphanumeric
first character. A service without a network entry joins `default`, which
normally resolves to `<project>_default`. Use `network_mode: none` to opt out.

Native Wick Compose supports up to eight private Linux bridges in one
project. Each container gets a veth on each selected bridge. DNS returns
an address on the first shared bridge in the normalized project order.
The first attached bridge in that order carries default traffic and
published ports. Containers reject routes to unattached bridge subnets.
Inspect NetworkSettings.Networks for each endpoint's address.

A multi-bridge layout reserves the pool for that project. External networks
still require a single bridge. Stop and remove the previous
layout before changing the network set. Unused definitions reserve no
network. Check `wick compose config --networks` for an implicit `default`.
The disposable macOS test is `python3 src/wick/harness/compose_bridges_test.py /opt/homebrew/bin/wick`.

To use a pre-created network, run `wick network create team.local` and set
`external: true` alongside `name` under `networks.backend`. An external
network without a name uses its key literally. Both Wick and Docker Compose
can join it. Wick rejects a missing external network before starting
containers. The network remains available after `down`.

Projects using the same name can reach each other by service DNS. Wick
rejects different network names and duplicate service aliases across projects
before startup. An exited container releases its implicit bridge and DNS
alias. It retains its container name and writable root. A resume checks
the bridge and alias again, so stop the conflicting project first.
Explicitly created networks still require removal of all members before
`network rm`.
Each project's `down` removes only its own containers. Inspect shows the
effective name and the running container's private IPv4 address.

`extra_hosts` also accepts a list such as `["dev.test=192.0.2.8", "v6:[::1]"]`.
Wick writes up to 64 entries into a 4096-byte guest `/etc/hosts` including
localhost records on each launch. Mounts masking this file are rejected.
IPv6 entries provide name lookup only. The private bridge routes IPv4.
`host-gateway` requires that bridge and resolves to its gateway (normally 10.74.0.1). A live Alpine
probe could reach the other project's HTTP service but could not reach a
listener bound to 127.0.0.1 on the Mac. Mac loopback forwarding remains disabled.

### Network-scoped aliases

On a user-created bridge, Docker create and run accept repeatable
`--network-alias` and its hidden spelling `--net-alias`, including the
`container create` and `container run` routes. Aliases accompany a network
name or ID and may be combined with IPv4 assignment. Compose services
can declare `networks.<name>.aliases` when attached to a single bridge.
`compose run --use-aliases` additionally advertises the service name and
configured aliases for the one-off container; by default it advertises
only its unique and container names. Explicit false restores the default.
The service identity remains unique even when DNS names are shared.

The private DNS resolver accepts up to eight explicit single-label aliases
per container and returns matching active slot addresses, including
aliases shared with other containers. Inspect reports endpoint aliases.
The resolver retires aliases when slots stop and restores them on restart.
The built-in Docker network modes reject explicit aliases. Multiple
per-network alias sets, advanced Docker network attachment syntax,
post-create network connect/disconnect, and stock Compose one-off
container creation are outside the currently supported network paths.

Docker CLI 29.10.2 `cli/command/container/opts.go` defines the repeated
flag spellings and endpoint configuration; Compose 5.8.1
`cmd/compose/run.go` and `pkg/compose/create.go` define one-off alias
selection. The offline regression is
`python3 -B src/wick/harness/network_alias_cli_test.py zig-out/bin/wick`.
The disposable engine regression is
`python3 -B src/wick/harness/network_alias_test.py zig-out/bin/wick`.

## Service labels

```yaml
services:
  api:
    image: alpine
    label_file: [common.labels, local.labels]
    labels:
      tier: api
      com.datadoghq.ad.logs: '[{"source":"test","service":"api"}]'
```

Wick accepts [label_file](https://docs.docker.com/reference/compose-file/container-spec/#label_file)
as a single path or an ordered list relative to the first Compose file.
Later files override earlier entries. Inline `labels` take precedence and
accept a mapping or a list of `key=value` strings. Bare inline keys have
empty values. File references can use earlier file values. Host variables
and project environment values are available to Compose YAML interpolation
and excluded from label file expansion. Labels are visible metadata and
should never contain credentials.

Configuration and startup resolve selected label files before any engine
changes. Build-only inputs, inactive services and lifecycle commands skip
the reads. Missing files abort startup without disrupting running services.
The planner hashes sorted effective labels. Changing only file paths, key
order or masked values preserves existing containers.

Engine v1.52 container list and inspect include these labels alongside Wick's
ownership labels. The engine reserves `com.docker.compose.*` and accepts up
to 128 user labels within 4 KiB of encoded JSON per container. Startup with
labels requires the pool's `container_labels` capability. These are service
labels, separate from BuildKit image labels. The [monitoring adapter](MONITORING.md) exposes a limited set of labels to an isolated Agent.

## Including subprojects

Use [Compose include](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/14-include.md)
to load services and their resource declarations into one Wick project.
Use [extends](#service-inheritance) to inherit a single service instead.

```yaml
name: demo
include:
  - cache/compose.yaml
  - path: [database/compose.yaml, database/dev.yaml]
    project_directory: database
    env_file: [defaults.env, local.env]
services:
  api:
    image: alpine
    depends_on: [db, cache]
```

Include paths, explicit environment files and the project directory resolve
relative to the including project. Within a path list, later files override
earlier ones. The first file's directory is the default child directory.
Nested includes, binds, service environment and label files, file secrets
and build contexts use that child directory.

The child's optional `.env` supplies interpolation defaults unless explicit
files are listed. The shell and parent environment take priority. Child
defaults stay scoped to that branch. Services and named resources use the
root project name. As observed with Docker Compose 5.8.1, the parent takes
precedence over included definitions, and earlier include entries take
precedence over later ones. The final project handles profiles, dependency
ordering and reconciliation.

Wick accepts up to 16 included local YAML files across the tree. They
share the project input and expansion budgets with the root and inherited
templates. Cycles and unreadable required files abort before execution.
Unknown include fields fail schema validation even when Compose 5.8.1
ignores them. Remote and stdin includes are unsupported.

## Service inheritance

Wick implements [Compose extends](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/05-services.md#extends)
for local services and regular files. A library can supply templates without
adding those services to the running project.

```yaml
services:
  api:
    extends: {file: templates/base.yaml, service: common}
    environment: {MODE: api}
  worker:
    extends: api
    command: [./worker]
    environment: {MODE: worker}
```

Here both services inherit the library settings. The worker replaces the
command and MODE independently. A same-file parent remains a normal project
service. Declare referenced volumes, secrets and dependency services in the
consuming project. External files contribute only the requested service and
its ancestors.

Wick interpolates each document once, resolves inheritance within that
document, then applies the ordered project overrides. Inherited file paths
for binds, environment files, label files and build contexts follow the
declaring file. Dockerfiles stay relative to their build context. Use
`!reset` or `!override` on a child field to discard inherited values.

The resolver caches up to 16 external documents per invocation and bounds
active inheritance traversal to 16 edges. All YAML inputs share the 256 KiB
project limit, parser event budget and expansion limits. Remote sources and
stdin as an extends target are unsupported. The disposable stack test
verifies that a rejected cycle leaves the running project intact and that
edits affecting only one child replace only that container.

## Project overrides

```sh
wick compose config
wick compose -f compose.yaml -f local/dev.yml plan
wick compose -f compose.yaml --file local/dev.yml -f local/test.yml up -d
```

Without explicit files Wick searches the working directory for the first
of `compose.yaml`, `compose.yml`, `docker-compose.yml`, `docker-compose.yaml`.
It then loads the first available override in Docker Compose 5.8.1 order,
`compose.override.yml`, `compose.override.yaml`, `docker-compose.override.yml`,
`docker-compose.override.yaml`. Explicit `-f` or `--file` disables discovery.
Specify files in merge order. One may be `-` for stdin. File arguments
are relative to the invocation directory. Wick does not search parents
or select files through `COMPOSE_FILE`.

Wick interpolates each file before applying the
[Compose merge rules](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/13-merge.md).
Commands, entrypoints and health test arrays replace earlier values.
Environment entries, build arguments and dependencies merge by key.
Service environment files append in order. A later mount or secret grant
replaces the entry at the same container target. Duplicate short TCP port
mappings collapse. Overlay mapping values accept `!reset` to remove a field
and `!override` to replace a complete field, for example `ports: !reset []`.
Other YAML tags and tagged sequence items are unsupported.

Service file reads, relative path resolution, profile selection and
planning use the merged project. The three-slot VM test checks stable IDs
after rewriting a local override, a missing env file before any mutation,
and replacement of only the edited service.

## Profiles and service selection

```sh
wick compose config --profiles
wick compose --profile dev --profile test config --services
wick compose plan api
wick compose up -d api
wick compose up -d --no-deps --force-recreate api
wick compose --profile '*' down
```

Services without profiles participate by default. Repeat the global
`--profile` option or set comma-separated `COMPOSE_PROFILES` through the
shell or project environment. Explicit flags replace the environment list.
A single matching profile enables a service. Quote the wildcard to enable all.

Naming services on `up` or `plan` activates their profiles and selects only
those services and their transitive dependencies. Enable any separate
dependency profiles explicitly. Use `--no-deps` to omit dependency startup
and readiness waits. Targeted `--force-recreate` forces only named services.
`up --always-recreate-deps` forces replacement of implicit direct and transitive
dependencies, including all their replicas. Named services still reconcile
normally unless `--force-recreate` is also set. With no service arguments all
active services are targets, so the flag alone does not force replacement.
`--no-deps` omits implicit dependencies, and `--no-recreate` is incompatible
with an enabled `--always-recreate-deps`. The flag also works with dry-run
and `wick compose plan`; `--always-recreate-deps=false` restores normal
reconciliation. This follows Compose 5.8.1 `cmd/compose/up.go`,
`cmd/compose/create.go` and `pkg/compose/create.go`.

Run `python3 -B src/wick/harness/compose_always_recreate_deps_test.py PATH_TO_WICK`
with a signed runtime to check container identity, replica replacement, dry-run
and cleanup on a disposable engine.
Build links still participate in Bake without using extra container slots.
Explicit `build` includes runtime dependencies only with `--with-dependencies`.

`ps`, `start`, `stop`, `restart` and `down` operate on active services or just the named
targets. Unselected containers retain their slots and port reservations.
The project still goes through parsing, interpolation and command-specific
validation. Inactive services skip service environment file reads, secret
materialization, builds and pulls.

The three-slot stack test exercises a profiled tool, worker and database,
a linked build input and inactive peers with unavailable inputs. It verifies
container IDs across repeated startup, forced replacement and teardown.

## Inspection and one-off commands

```sh
wick compose ps -a
wick compose ps -q api
wick compose ps --format json
wick compose ps --no-trunc --format json
wick compose ps --filter status=exited
wick compose logs -f --since 15m --tail 20 api db
wick compose exec -T --index 2 api sh -c 'pwd && env'
wick compose exec -d api ./background-task
wick compose run --rm -T -e MODE=test -w /app api ./test
```

The client selects project and service owners from a validated Wick pool
snapshot, then addresses the full container IDs. The reference CLI is Docker
Compose 5.8.1. Wick uses Engine v1.52 ContainerLogs, ExecCreate, ExecStart,
ExecInspect, ContainerAttach and ContainerWait.

- `ps` lists running containers by default. Use `-a` for all states,
  `--status` for running, created or exited, `--services` for distinct
  service names or `-q` for IDs. `--filter status=STATE` includes matching
  stopped containers without `-a` and combines with `--status` by union.
  `--dry-run` before or after `ps` queries the current snapshot and returns
  the same listing as ordinary `ps`, matching Compose v5.8.1.
  `--orphans` defaults to true and includes containers whose service is
  absent from the loaded project, including inactive profiles. Use
  `--orphans=false` for active services only. Explicit service arguments
  still restrict the listing. This follows Compose 5.8.1 `cmd/compose/ps.go`
  for file-based projects. Wick still requires a Compose file for `ps`.
  Repeated `--filter` uses the last value. Other filter keys are unsupported.
  States are limited to the pool snapshot (created, running, exited and
  restarting). JSON emits one object per line with ID,
  Name, Project, Service and State. JSON IDs default to 12 characters.
  Use `--no-trunc` to show the full ID, matching Compose v5.8.1
  `cmd/compose/ps.go` and `cmd/formatter/container.go`. Quiet output always
  prints full IDs. The table currently shows name, service, state and ports
  without truncation. Command display and other reference formatter fields
  remain unsupported. The disposable socket regression is
  `python3 -B src/wick/harness/compose_ps_dry_run_test.py PATH_TO_WICK`.
  The disposable runtime regression is
  `python3 -B src/wick/harness/compose_ps_filter_test.py PATH_TO_WICK`.
  Orphan listing and removal share the disposable runtime regression
  `python3 -B src/wick/harness/compose_orphans_test.py PATH_TO_WICK`.
- `logs` reads retained output and `-f` follows the selected containers
  concurrently. `--dry-run` before or after `logs` still reads the Engine
  and streams output, as in Docker Compose v5.8.1. Explicit `--dry-run=false`
  remains unsupported. `--since TIME` includes lines at or after a shared cutoff.
  `--until TIME` excludes lines at or after its cutoff and ends live following
  when that time arrives. Both filters can be combined.
  Use a duration such as `42m` or `1h30m`, nonnegative Unix seconds, or a UTC
  timestamp ending in `Z` copied from `logs -t`. Timestamps accept up to nine
  fractional digits. Local dates and numeric zone offsets remain unsupported.
  Use `--index N`, `--tail N`, `-t` for timestamps or `--no-log-prefix`.
  Terminal labels align as in foreground `up`. Use
  `--no-color` for monochrome labels or `wick compose --progress=json logs`
  for [base64 stream events](PROGRESS.md). Redirected text keeps the plain
  `service-1 | ` prefix. The pool permits 32 simultaneous live log subscriptions.
  Interrupting the reader leaves the services running. The disposable socket
  regression is `src/wick/harness/compose_logs_until_test.py`. The runtime
  cutoff regression is `src/wick/harness/compose_logs_since_test.py`.
- `exec` selects replica 1 unless given `--index N`. When stdout is a terminal,
  Wick resolves the container and shares the Zig terminal path
  with `wick exec -it` for raw mode, resize and restoration.
  Use `-T` or `--no-TTY` to force native pipe streaming. Redirecting stdout selects pipes unless
  `--no-tty=false` requests a terminal. Attached interactive TTY input
  requires a host terminal. The hidden `--tty` (`-t`) flag is accepted
  with either boolean value and has no effect, matching Compose v5.8.1
  `cmd/compose/exec.go`. Input is attached by default. Use
  `--interactive=false` (or `-i=false`) to disable forwarding client stdin
  while keeping output streaming and exit status. `--interactive` and `-i` enable input.
  Disconnecting does not signal the guest command.
  Use `-d` or `--detach` to submit a command without attaching its streams
  or waiting for its exit. The command receives no client input and its
  output is discarded. Wick permits one active exec per container.
  `--dry-run` before or after `exec` resolves the running replica but skips
  exec creation and startup. Detached previews return success without output.
  Attached previews (including `-T`) fail, matching Compose v5.8.1.
  Explicit `--dry-run=false` performs ordinary exec. Verify the read-only
  preview, false override, interactive input and hidden TTY flags with
  `compose_exec_dry_run_test.py`.
  Run `python3 -B src/wick/harness/compose_exec_detach_test.py PATH_TO_WICK`
  to check detached execution, replica selection and cleanup.
- `run -t` and `run --tty` explicitly allocate a terminal. With no
  explicit flags, Compose selects a terminal from stdout and falls back
  to pipes for redirected stdin. `-T` or `--no-tty` disables allocation,
  including the legacy `--no-TTY` spelling. Explicit false values reverse
  the corresponding option. Mixing `--tty` and `--no-tty` is rejected.
  Interactive terminal input requires a host terminal, including detached
  run requests. Use `-i=false` for output-only TTYs. Foreground terminal
  runs share raw streaming, termios restoration and resize handling with
  Docker run. TTY output is merged. The Compose service YAML `tty` field
  remains unsupported.
- `run --rm` creates one temporary container on the service network with
  its own generated DNS alias. It inherits the service environment, mounts,
  secrets and entrypoint. Arguments replace the command. Use `-u USER[:GROUP]`
  or `--user` to override the service identity for the temporary container.
  Explicit UID zero is rejected, as with Docker run. Use `--entrypoint` to
  replace the entrypoint and clear the configured command unless arguments
  follow the service name. Quoted scalar arguments use the same parser as
  service entrypoints. An empty override clears the entrypoint and requires
  a command. Use `--name NAME` to choose a temporary container name (2–64
  characters, excluding reserved ID forms) or repeat `-l KEY=VALUE` to merge
  and override service labels, including `label_file` values. The planner
  rejects names that conflict with selected dependencies or occupied slots.
  Compose ownership labels remain reserved. Container inspect reports the
  effective `Config.Entrypoint`, `Config.Cmd`, `Path` and `Args`. The disposable `compose_entrypoint_test.py`
  harness verifies process output, exit status, inspect and cleanup. Service port
  publications, replica count and health checks are omitted. Dependencies
  start first unless given `--no-deps` and remain available after exit.
  Repeat `-v` or `--volume` to add or replace mounts by container destination.
  Declared volume keys use the project volume name. Other named sources use
  the engine volume name. Relative CLI bind sources resolve from the current
  directory. Anonymous destinations receive temporary storage removed with
  the attached one-off container. Short syntax supports `ro` and `rw`;
  existing bind grants and the eight-mount limit apply, including up to eight CLI flags.
  Engine names reserved for generated
  anonymous volumes are rejected. Run `python3 -B
  src/wick/harness/compose_run_volume_test.py zig-out/bin/wick` to exercise
  the override and cleanup paths.
  SIGINT and SIGTERM during the attached run request forced removal using
  the temporary container ID.
- `run --detach` (or `-d`) returns the full container ID after startup.
  Without `--rm`, the job and its logs remain available through Docker
  inspect, logs, wait and rm. `--rm` removes the container on exit.
  Detached auto-removal leaves generated anonymous volumes for volume prune.
  One-off containers use Wick’s generated service alias and are excluded
  from ordinary service reconciliation. Remove retained jobs explicitly by
  ID or with orphan cleanup. Up and run preserve active jobs.
  Attached runs still require `--rm`. Both modes omit the service restart
  policy and health check. Run `python3 -B
  src/wick/harness/compose_run_detach_test.py zig-out/bin/wick` for the
  detached lifecycle regression. The companion `compose_run_detach_wire_test.py`
  exercises create, start and failed-start cleanup through a disposable
  Engine API socket without a VM.
- `run --quiet` (or `-q`) selects the quiet progress display, as in
  Compose 5.8.1 `cmd/compose/run.go`. Guest stdout, stderr, exit status and
  detached container IDs are preserved. `--quiet=false` restores the
  selected progress mode. Dry-run previews retain Wick’s action output.
  The disposable socket regression in `compose_run_interactive_test.py`
  covers dependency startup and both output streams. The managed
  `compose_run_detach_test.py` also checks quiet runs and dependency reuse.
  The separate upstream
  flags `--quiet-build` and `--quiet-pull` suppress the corresponding startup
  progress for run and up. Container output and lifecycle progress remain visible.
- `run --dry-run` (or `--dry-run run`) previews the one-off startup using
  the current engine snapshot. It accepts attached and detached requests,
  including attached previews without `--rm`. It lists pulls, dependency
  actions and one-off create/start actions without executing the command,
  creating containers or preparing images. Forced refreshes and builds list
  their actions and require a subsequent plan after the image changes.
  Output uses Wick's action format. Explicit `--dry-run=false` restores
  normal execution requirements. Run `python3 -B
  src/wick/harness/compose_run_dry_run_test.py PATH_TO_WICK` to verify the
  read-only requests against a disposable socket.
- Attached exec and run propagate guest exit status and accept `-T`, `-w DIR` and
  repeated `-e KEY=VALUE` or `-e KEY` to inherit a shell or project value.
  One-off runs also accept `--env-from-file FILE`. Exec and run accept piped stdin.
  Run enables stdin by default, accepts `-i` or `--interactive`, and disables
  guest input with `--interactive=false`, overriding service `stdin_open`.
  Detached runs set the container stdin configuration without attaching the
  client input stream. Compose run uses separate stdout and stderr without
  terminal allocation. The disposable socket regression is
  `src/wick/harness/compose_run_interactive_test.py`. The managed stream
  regression in `src/wick/harness/exec_stream_test.py` checks guest input and EOF.
  Run `python3 src/wick/harness/compose_exec_test.py zig-out/bin/wick` for
  Bash stdin, quoted arguments, executable scripts and curl on port 8080.
  In private network namespaces, services can also bind low ports without
  capabilities. See [guest setup](DETACHED.md#private-service-ports-and-hostnames).

The disposable three-slot stack test verifies exit 17 on both command paths,
interrupted follow and foreground removal, stable service IDs, dependency
startup and live output from replica 2 while replica 1 stays idle.

## Read-only root filesystems

Set `read_only: true` on a service to protect its root filesystem. Wick maps
this to Docker Engine v1.52 ContainerCreate `HostConfig.ReadonlyRootfs`.
The same option is available as `wick run --read-only` and
`wick create --read-only`. Inspect the flag under `HostConfig`.

```yaml
services:
  app:
    image: busybox:1.37
    command: ["sleep", "300"]
    read_only: true
    volumes: ["data:/data"]
volumes:
  data: {}
```

The app can write to `/data`. Set `read_only` on an individual mount or
use `:ro` to protect that mount too. The root defaults to writable.
An override with `read_only: false` restores that default. Changing the
effective setting replaces the affected service on the next `up`.

## Private temporary storage

Use `tmpfs: /tmp` or `tmpfs: [/tmp]` to give each container a writable
scratch directory, including when `read_only: true`. Wick sends Docker
Engine v1.52 ContainerCreate `HostConfig.Tmpfs` with `{"/tmp": ""}`.
The equivalent CLI option is `--tmpfs /tmp` on `wick run` and `wick create`.

```yaml
services:
  app:
    image: busybox:1.37
    read_only: true
    tmpfs: /tmp
    command: ["sh", "-ec", "echo ready >/tmp/status && cat /tmp/status"]
```

Each mount is limited to 16 MiB and 4,096 inodes. Execution from the
mount is disabled. Files disappear on container replacement. Use a named
volume for persistent data. Wick rejects other targets, mount options
and volumes mounted at or below `/tmp`. Long-form `volumes` entries with
`type: tmpfs` remain unsupported.

## Service mounts

Combine live source, a nested dependency volume and a separate config file
with the [Compose service volumes syntax](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/05-services.md#volumes).
Managed Wick accepts Mac paths under your home directory, `/Volumes`
and `/private/tmp`. Wick resolves `/tmp` to `/private/tmp`. Several
projects can mount unrelated directories concurrently. A source may be
outside the Compose directory. The same policy applies to Docker API
clients. The separate network limit still allows only
one private bridge at a time.

Each mount opens its source when the container starts. Wick does not scan
these roots or copy project files. Writes to writable binds change files on
the Mac. Use `:ro` when possible. Wick rejects symlinks, missing paths and
mounts that would include `~/.wick`, including a bind of your entire home.
For a different directory or a stricter boundary, start the engine with
`--project-ro DIR` or `--project-rw DIR`. This explicit grant replaces
the default paths.

For this example, use the managed local runtime with its [volume disk](VOLUMES.md).
Create `src/node_modules` and `src/app.ini`
on the Mac before startup.

```yaml
name: demo
services:
  app:
    image: alpine
    command: sleep 300
    volumes:
      - ./src:/app:ro
      - type: volume
        source: deps
        target: /app/node_modules
        volume: {nocopy: true}
      - type: bind
        source: ./src/app.ini
        target: /etc/app.ini
        read_only: true
        bind: {create_host_path: false}
volumes:
  deps: {}
```

For an anonymous volume, use `- /app/node_modules` or omit `source` from
the long volume entry above. No top-level declaration is required.
Each replica gets separate storage. Compose reuses it by target when
recreating a container. Use `wick compose up -d --force-recreate -V`
(`--renew-anon-volumes`) to start with fresh volumes. Plain `down` leaves
the volumes on disk. A subsequent `up` creates new ones. Use a named
volume for data that needs to survive this cycle. A one-off `run --rm`
cleans up its anonymous volumes on exit.

Use `down -v` or `down --volumes` to remove named volumes referenced by
selected services and anonymous volumes attached to the removed containers.
Preview the names with `down --dry-run -v`. The engine retains volumes still
in use. Bind mounts and detached anonymous volumes from earlier runs are
left alone. After plain `down`, a later `down -v` can still resolve named
volumes from the Compose file.

Use `down --rmi local` to remove implicitly named build images and
`down --rmi all` to also remove explicit service image references. The
selected services and enabled profiles determine the image names. Cleanup
runs after container removal, including when no project containers remain.
Combine with `-v`, or preview with `--dry-run`. Image references are
normalized and deduplicated. Missing images are tolerated and images
reported in use by the engine are retained.

The implementation follows the named and implicit-image paths in
[Compose v5.8.1 internal/images/prune.go](https://github.com/docker/compose/blob/v5.8.1/internal/images/prune.go).
Wick does not yet track Compose image ownership labels in its catalog, so
`local` does not identify explicitly tagged local builds. Label-based
orphan and dangling image reclamation are also outside this path. Use
`down --rmi all` for explicit service tags.

Run `python3 -B src/wick/harness/compose_rmi_test.py PATH_TO_WICK` for the
disposable socket regression and `python3 -B src/wick/harness/compose_rmi_live_test.py
PATH_TO_WICK` with a signed runtime for image retention and removal.

Run `python3 src/wick/compose/anonymous_test.py` with a built client and
an installed Wick engine to exercise this lifecycle in a temporary home.

Wick accepts up to eight mounts per container, including multiple views of
the same volume. Mount targets must be distinct absolute paths. Parents
attach before children. Beneath a writable bind, Wick can create missing directories
for a nested volume mount. A read-only bind requires an existing target.
An empty volume receives the image directory contents before binds attach
unless `nocopy: true` is set. Dependencies stay on guest ext4. An empty
mountpoint directory can remain on the Mac.

Multiple live services and replicas can share the authorized [project](PROJECTS.md) directory
and its existing descendants. A read-only export requires every bind to
be read-only. Each bind keeps its own permission on a writable export.
For a file bind, in-place edits remain visible. An editor that replaces the
file by rename leaves the mount on the original inode. Mount the enclosing
directory for replacement visibility, or restart the service to rebind it.
Synchronized workspaces still require the exact export root and one active service.

Run the [hardware acceptance](#hardware-acceptance) command with
`--mounts` immediately before the kernel path for the focused test.
The full suite includes the same test. It checks live config edits,
nested writes, read-only aliases, unauthorized paths, restart, volume
persistence and cleanup after a missing nested destination. A guest setup
failure after detached start appears as exit 126. Inspect and remove the
exited container or use `compose down`. Named volumes survive removal.

## Local TCP and UDP ports

Use short syntax. The default protocol is TCP. Wick maps an omitted host address to `0.0.0.0`
at launch. This publishes on all IPv4 interfaces, including the LAN.
Use `127.0.0.1:8080:80` to restrict access to the Mac. Explicit loopback
requests never fall back to a wildcard if macOS denies a low port.
The normalized config preserves the omitted field for Compose
comparison. Each host port and protocol pair must be unique across the pool. A container port
may be reused by other services or reached through multiple host ports.

```yaml
services:
  web:
    image: nginx:alpine
    ports: ["8080:80", "127.0.0.1:8081:80/tcp"]
  proxy:
    image: nginx:alpine
    ports: ["8082:80"]
```

With `-Dwick-nat=true` the [pool relay](NETWORK.md#publish-local-services)
supports eight mappings per service and 32 across the pool.
Compose rejects other host addresses and dynamic
port allocation. To publish both protocols on one number use
`ports: ["5000:5000/tcp", "5000:5000/udp"]`. `wick compose ps`, `docker ps`, `docker port` and inspect
report active bindings. Rebuild the Wick client and engine together.

For a one-off run, `wick compose run --rm -p 127.0.0.1:8089:80 web`
replaces the service's declared mappings with the requested binding.
Repeat the flag for multiple fixed TCP or UDP mappings. Use `-P` to retain
the service mappings instead. The two options are mutually exclusive.
Other services keep their configured bindings, and the temporary listeners
are released when the one-off container exits.

Planning detects duplicate assignments and accounts for retained services
outside the file. Before applying a plan, `up` probes new host ports on
the Mac. A different process can acquire a port between preflight and start.
The engine rolls back any listeners it added for the failed start. A
previous container already removed for replacement cannot be restored.

Run the BusyBox regression with Docker Hub access and the pinned
kernel. It publishes five ports across three services, holds a request
through a sibling restart and replacement, and tests rollback and reuse.

```sh
work=$(mktemp -d)
mkdir "$work/stage"
zig build wick-client -Doptimize=ReleaseSafe
zig build wick-cli -Dwick=true -Dtree=true -Dwick-parity=true -Dwick-nat=true \
  -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  zig-out/kernel-stream/Image --compose-ports zig-out/bin/wick
```

## Replicas and DNS

Set `container_name: es` on a service such as `elasticsearch` to use
`wick exec es` alongside `wick compose exec elasticsearch`. The service
and project labels remain unchanged. Changing the name triggers recreation.
One-off `compose run --rm` containers use generated names. Custom names
must be 2–64 ASCII letters, digits, dots, underscores or hyphens, starting
with a letter or digit. Names resembling short or full container IDs are
reserved. Names are unique across the engine ignoring case, so a named
service cannot scale above one replica. See the [lifecycle test](../src/wick/compose/container_name_test.py).

Use `--no-recreate` to preserve existing direct and transitive dependency
containers, including resumable stopped dependencies, when running a
temporary command. Missing dependencies are still created. The one-off
container always uses the current service configuration.

Native Compose rejects `deploy`, including replicas, endpoint modes and resource limits.
Use service-level `mem_limit`, `cpus` and `pids_limit` for per-container
limits, including one-off runs. For example, `mem_limit: 1.5G` sets a
ceiling of 1,610,612,736 bytes.
Available memory still depends on VM capacity. See the
[controller ranges](DETACHED.md) for Wick's CPU and process limits.
Resource reservations remain unsupported. Bind sources beginning with
`~/` resolve against the invoking user's HOME and must already exist.

Use service `scale` to set the desired count. The default is one.
Networked replicas use [private DNS round robin](NETWORK.md#private-pair-network).

```yaml
name: demo
services:
  api:
    image: alpine
    command: sleep 300
    scale: 3
```

```sh
wick compose up -d
wick compose plan --scale api=5
wick compose up -d --scale api=5
wick compose up -d --scale api=0
```

Repeat `--scale SERVICE=N` for distinct services. Overrides last one invocation.
The next plain `up -d` restores the file's counts. Zero removes all instances
and skips startup for that service. An enabled service requiring a zero-count
dependency fails preflight. The total must fit the configured pool including
unmanaged containers and services omitted from the file. Scaled services cannot publish a host port. Live binds can span replicas. Synchronized workspaces remain limited to one instance.

The planner indexes existing containers by project, service and positive
number. Scaling preserves healthy or unhealthy running containers with the
same image digest and settings. It fills holes without renumbering survivors
and removes surplus numbers highest first. Plan output uses the service name
for the first instance and `api[2]` for the second. Dependency barriers cover
every desired replica. A failure rolls back newly created IDs. Stop, restart
and down visit existing numbers even after the file's count changes.

DNS round robin rotates live addresses with zero TTL. An unhealthy running
replica can still receive traffic in this mode. Wick has no automatic
rescheduling or continuous reconciliation yet.

Run the five-slot hardware regression with the pinned kernel and Docker Hub
access. It checks ID retention, a deleted middle instance, an unhealthy
non-primary replica, rollback, shared image preparation and live DNS rotation.

```sh
work=$(mktemp -d)
mkdir "$work/stage"
zig build wick-client -Doptimize=ReleaseSafe
zig build wick-cli -Dwick=true -Dtree=true -Dwick-parity=true \
  -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  zig-out/kernel-stream/Image --compose-replicas zig-out/bin/wick
```

## Private ports

An ordinary service may declare multiple private ports with `expose`,
including TCP and UDP ranges. For example, `expose: [3306, 33060]` leaves
both database ports private. Use `ports` to publish a port on the host.

The [deploy rejection test](../src/wick/compose/vip_test.py) checks that
`config` and `up` reject deployment settings before contacting the engine.

## Job dependencies and shutdown

Short dependencies and `service_started` wait for the Engine start response.
Use `service_completed_successfully` for one-shot jobs. Wick waits once per
job ID before the first dependent, using Engine v1.52 ContainerWait with a
300-second receive timeout. A failed wait or nonzero exit aborts startup and
rolls back containers created during this invocation. Successful jobs remain
available for logs. The next `up` runs exited jobs again.
Long syntax defaults to `required: true` and `restart: false`. Wick rejects
optional dependencies and restart propagation.

```yaml
services:
  migrate:
    image: alpine
    command: [sh, -ec, "echo migrating"]
  api:
    image: alpine
    command: sleep 300
    stop_signal: SIGINT
    stop_grace_period: 5s
    depends_on:
      migrate:
        condition: service_completed_successfully
```

`wick compose stop [SERVICE...]` stops running services in reverse dependency
order and preserves containers. `wick compose start [SERVICE...]` starts
existing stopped services in dependency order and skips running services.
With Docker Compose 5.8.1's `start --wait`
(`cmd/compose/start.go`, `pkg/compose/start.go`), Wick waits for running
or healthy status of selected existing containers, including already running
replicas. It preserves IDs and leaves containers available on readiness
failure. A positive `start --wait --wait-timeout SECONDS` limits the final
readiness phase across the selected replicas after existing containers have
started. Zero and negative values retain Wick's default readiness watchdog.
The timeout has no effect without `--wait`.
Run `python3 -B src/wick/harness/compose_start_wait_test.py PATH_TO_WICK`
to check the native CLI through a disposable engine socket. Append
`--live` for a guest-backed health and retention check using a signed runtime.
`wick compose restart [--no-deps] [SERVICE...]` also restarts running services.
Docker Compose 5.8.1 exposes `--no-deps` to skip dependent restarts. Wick
already limits restart to selected services (all active services when none
are named), including when this flag is supplied. Explicitly selected
services retain dependency order. Restart propagation with
`depends_on.*.restart: true` remains unsupported. Start and restart neither
create missing containers nor apply configuration changes.

`working_dir` overrides the image's configured working directory. Inspect
reports the effective configured value in `Config.WorkingDir`. One-off
`run --workdir` and `exec --workdir` apply to the temporary container and
exec process respectively.

`hostname` sets the container's Linux hostname independently of its service
name and `container_name`. Wick accepts dot-separated hostname labels up to
63 bytes each and 64 bytes total. Omitting it uses the short container ID.
The same setting is available through `wick run` and `wick create` with
`--hostname` or `-h`.

`stop_signal` overrides the image's `StopSignal` for graceful stop and
restart. The fallback is `SIGTERM`. Use standard Linux signal names with or
without the `SIG` prefix or quoted numbers from 1 through 31. Changing the
setting takes effect on recreation. A zero timeout skips straight to `SIGKILL`.

`wick run` and `wick create` accept `--stop-signal`. Use `wick stop -s SIGINT`
or `wick restart --signal SIGINT` with a container name for a one-time
override. `wick kill --signal USR1` sends a signal without a grace period.

Within one VM session, `up -d` reuses a stopped container's ID, writable
root and logs when the image and configuration still match and the guest
retained the root. Otherwise it recreates the container. Use
`up -d --force-recreate` to replace retained state explicitly. If a later
startup step fails, rollback stops resumed services without removing them.
See [detached lifecycle](DETACHED.md) for exclusions.
Engine restrictions on in-place restart still apply, including active exec
sessions and paused containers.

Shutdown defaults to 10 seconds. The guest supports 0–30 whole seconds.
Specify service durations in seconds or equivalent integral multiples of
1000ms. Use `-t SECONDS` or `--timeout=SECONDS` to override the grace period
for stop, restart, down or replacement and rollback during up. Zero forces
immediate termination. Run `python3 src/wick/compose/lifecycle_test.py SOCKET`
against a disposable pool with three free slots and Alpine available.

## Restart policies

The [service restart field](https://docs.docker.com/reference/compose-file/services/#restart)
controls what happens when a container process exits.

| Setting | Behavior within one pool session |
| --- | --- |
| `"no"` or omitted | Leave the container exited. |
| `on-failure` | Retry nonzero exits until stopped. |
| `"on-failure:3"` | Allow three retries after the initial launch. A zero limit means unlimited retries. |
| `always`, `unless-stopped` | Retry any application exit, including success. Explicit stops suppress both policies. |

Wick keeps container state only for the lifetime of the VM. Neither policy
restores containers after engine shutdown. Both preserve container ID, logs,
writable root, live bind grants and port reservations across automatic retries.
Setup errors such as an unknown image user end the launch. An unhealthy
probe alone does not trigger a retry. Each new process starts with fresh
health state.

The [guest supervisor](DETACHED.md#running-container-lifecycle) follows
[Moby v28.5.1 backoff](https://github.com/moby/moby/blob/v28.5.1/restartmanager/restartmanager.go).
The first delay is 100 ms and doubles up to one minute. A run lasting at
least 10 seconds resets the delay. Use `wick compose ps --status restarting`
to see pending retries. Docker inspect exposes `HostConfig.RestartPolicy`,
`RestartCount`, `State.Restarting` and the previous exit code during backoff.
Exec and stats are unavailable during the wait. Stop, forced removal and
VM shutdown cancel the pending retry.

Manual restart of a running service resets the retry budget without
incrementing the automatic restart count. Changing the policy causes
replacement on the next `up`. One-off `run --rm` drops the policy. Automatic
restart requires a pool container without auto-remove, a TTY or a
synchronized workspace. Foreground Compose can attach stdout and stderr
before a first start or a start from a stopped root. On an automatic retry,
Wick closes the old process streams before publishing the exit. Compose
5.8.1 follows the next process through the logs endpoint. Dependency restart
propagation (`depends_on.*.restart: true`) remains unsupported.

## Open stdin

Compose spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md
`stdin_open`, maps to Docker Engine v1.52 `Config.OpenStdin`. With
`stdin_open: true`, detached services keep an open input pipe even when
no client is attached. An automatic retry or a stopped service start
creates a fresh pipe. This setting neither allocates a TTY nor routes
Compose terminal shortcuts into the service. False and omitted values
share the previous default and configuration hash.

## Health checks

Use `service_healthy` to delay dependent creation until a prerequisite passes its
check. The check runs in the prerequisite container with its environment,
working directory, mounts and network. A string uses `/bin/sh -c`. An argv
list prefixed with `CMD` runs directly. `CMD-SHELL` takes one shell string.

```yaml
services:
  db:
    image: alpine
    command: [sh, -ec, "sleep 1; touch /tmp/ready; exec sleep 300"]
    healthcheck:
      test: [CMD, /usr/bin/test, -f, /tmp/ready]
      start_period: 5s
      start_interval: 100ms
      interval: 2s
      timeout: 1s
      retries: 3
  api:
    image: alpine
    command: sleep 300
    depends_on:
      db:
        condition: service_healthy
```

Wick inherits image checks and accepts timing overrides, `disable: true`
or `test: [NONE]`. The default interval and timeout are 30 seconds each.
The start period defaults to zero, the start interval to five seconds and
the retry threshold to three. Durations have millisecond resolution and
a 24-hour ceiling. Checks are limited to 32 command arguments and 2048
bytes including the test type and string terminators.

The client waits once per prerequisite replica ID using Wick's pool extension
`POST /containers/{id}/wick-health`. The worker holds one subscriber per
container while starting. Healthy returns 204. Missing checks, failure after
retries, exit or a second subscriber return 409. The receive timeout is
300 seconds of inactivity. Automatic restarts before readiness count
separately from failed probes. At the configured retry count the engine
reports the exit count and last exit code. A healthy probe or manual restart
clears that count. On failed startup Wick stops and retains the failing
container for `wick compose logs SERVICE`. Other newly created containers
roll back and pre-existing running services stay running. This barrier applies
during reconciliation only. Losing readiness later leaves dependents running.

Native Compose requests [probe diagnostics](PROGRESS.md) on both
`wick-health` and `wick-ready` with `X-Wick-Health: 1`. The worker sends
HTTP 102 with a bounded JSON sample in `X-Wick-Health` for counted retries
and before a final failure. A late subscriber gets the latest failure.
Clients omitting the header receive only the final response. The guest
pool v1 `h` frame appends the numeric result or `T` for a confirmed timeout
after the status and streak. The engine also accepts the original two
fields. Recovery and restart clear the previous failure.

The supervisor waits on a one-shot timerfd between checks and a launcher
pidfd while running. Both can park in the guest epoll set. Interactive exec
remains available. Each slot runs at most one probe. Timeout kills its process
group. Failures during the start period are ignored until the first success.
In-place restart resets readiness and the retry count.

Use `docker inspect` for the resolved check, status and failing streak.
Probe output is discarded. `wick events -f event=health_status` and
`docker events -f event=health_status` stream healthy and unhealthy
transitions live. Wick accepts repeated `--filter` / `-f` options for
`event`, `type`, `container` (name or ID prefix), `image` (exact recorded
reference), `scope` and `label`. Values within an event, type, container,
image or scope group are alternatives. Different groups and all label
predicates must match. Other filter keys are rejected. The native CLI
streams newline-delimited JSON. The pool permits four subscribers and
drops slow readers.

Docker Compose 5.8.1 reads `SystemTime` from `/info` before foreground
startup. Its `/events` subscription uses a Unix `since` timestamp and
container label filters. Wick replays up to 256 recent container events
in publication order, then streams live updates. Supported actions are
`create`, `start`, `die`, `destroy` and `health_status`. History ends
with the VM session. Network, volume and image events remain unsupported.

Run `python3 -B src/wick/harness/compose_foreground_test.py zig-out/bin/wick`
with a managed runtime, HVF, Docker CLI, the Homebrew Compose plugin and
registry access. It checks concurrent pulls, attached logs, fast exits,
automatic retry, stop and start, repeated socket activation and explicit
shutdown in a temporary home. The restart test requires live output from
both services before it sends SIGINT and checks for duplicate lines.

Run the health and lifecycle suites on a disposable five-slot pool using
the pinned streaming kernel and Docker Hub Alpine.

```sh
work=$(mktemp -d)
mkdir "$work/stage"
zig build wick-client check wick-compose-test
zig build wick-cli -Dwick=true -Dtree=true -Dwick-parity=true \
  -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  zig-out/kernel-stream/Image --compose-health zig-out/bin/wick
```

## Environment files and interpolation

Wick separates project inputs from the environment passed to a container.
For example, put `TAG=latest` in `.env` and `LOG_LEVEL=info` in `service.env`
beside the Compose file.

```yaml
name: demo
services:
  app:
    image: "alpine:${TAG:-latest}"
    env_file:
      - service.env
      - path: local.env
        required: false
    environment:
      APP_NAME: "${COMPOSE_PROJECT_NAME}"
      LOG_LEVEL: "${LEVEL:-warn}"
      REGION:
    command: ["sh", "-c", "echo $$APP_NAME $$LOG_LEVEL && exec sleep 300"]
```

The image uses `TAG`. The container receives `APP_NAME=demo` and, when
`LEVEL` is missing or empty, `LOG_LEVEL=warn`. The explicit mapping wins over
`service.env`. The bare `REGION` entry inherits the project value if available.
A missing bare key removes an image default. Use `REGION: ""` or `REGION=`
in list syntax for an intentionally empty value.

### Project inputs

The invoking shell has highest precedence. By default Wick loads `.env` in
the Compose file directory. Explicit `--env-file` paths resolve from the
invocation directory and replace that default. Later files override earlier
ones. With no flags, `COMPOSE_ENV_FILES` accepts a comma-separated list.
`COMPOSE_DISABLE_ENV_FILE=1` or `true` disables automatic loading.
`-p` overrides `COMPOSE_PROJECT_NAME`, followed by the last top-level `name` and
the directory fallback. The selected project name is available to service
expressions. Only explicitly requested values enter containers or builds.

```sh
wick compose --env-file dev.env --env-file overrides.env config --format json
wick compose config --no-env-resolution
wick compose config --no-interpolate --format json
wick compose config --environment
wick compose up -d
```

`config --environment` prints sorted `KEY=value` lines from the project
interpolation environment, including unused inputs and the resolved project
name. The output can expose sensitive shell or project values. Service-only
`env_file` values are excluded. It validates the project offline and accepts
`--no-env-resolution` to skip service environment files.

`wick compose config --no-consistency` renders incomplete projects for inspection.
Compose 5.8.1 and compose-go v2.17.0 (`loader/validate.go`) skip checks for
missing images and references, dependency cycles, mutually exclusive build and
network settings, replica consistency, healthcheck keywords, watch targets, and
mount conflicts. Wick follows this behavior for supported model fields, preserves
references in service output without inventing resource definitions, and continues
to parse, interpolate, merge, and normalize the project. The flag accepts explicit
`true` and `false`; the last occurrence takes effect. It works with `--format json`,
`-q`, `-o`, `--no-env-resolution`, resource and environment selectors, `--hash`, and
`--lock-image-digests`. Service-name listing and selected service dependency
expansion still require referenced services to exist.

Wick retains its existing field, type, path, and resource limits. Ordinary
positional config selection with interpolation and consistency checks enabled,
and unsupported model fields remain separate compatibility gaps.
The flag applies only to the offline config loader. Container operations retain
their existing validation and command scopes.

`wick compose config --variables` lists referenced interpolation variables and
their declared default, alternate and required attributes. It loads and merges
Compose files without substituting values, selecting profiles or resolving
service environment files. Table rows are sorted by name in Wick. JSON and YAML
are available through `--format`. Service arguments are ignored with a warning,
and `-o` leaves the inventory on stdout. Resource and hash selectors take
precedence over the inventory. The inventory accepts explicit boolean values
and the companion `--no-interpolate`, `--no-normalize`, `--no-path-resolution`
and `--resolve-image-digests` switches. Ordinary rendered config also supports `--no-normalize`,
`--no-path-resolution` and `--no-interpolate`. The `--resolve-image-digests`
switch applies only to the inventory.
With `--no-normalize` the inventory includes
references in the top-level name. No image digests are fetched during inventory.
Wick retains its existing YAML, file, merge and depth limits. Static
include and extends paths are supported; variable-dependent paths are
subject to the raw loader's existing local path constraints.

`config --no-normalize` skips implicit default networks, generated resource
names, implicit PID dependency edges, build Dockerfile defaults, and pull
policy alias rewriting. Bare build arguments remain null and long-syntax volume targets
retain their original spelling. Canonical short syntax, interpolation, path
resolution and environment resolution still apply. Consistency validation
remains enabled unless `--no-consistency` is also supplied.
Use `--no-normalize=false` to restore the default behavior. The flag applies
only to config, including its resource selectors and hashes. Unsupported
Compose fields and independent options such as `--no-path-resolution` retain
their existing compatibility limits.

Interpolation applies to YAML values before normalization, including image
tags, paths, commands and build arguments. Mapping keys stay literal. Use
list form for variable names that need substitution. Both `$NAME` and
`${NAME}` work. An unresolved plain reference warns and becomes empty.
Use `$$` for a literal dollar. Substituted values are never evaluated again.

Docker Compose 5.8.1 `cmd/compose/config.go` and compose-go v2.17.0
`loader/loader.go` distinguish untyped config rendering from typed project
selectors. `config --no-interpolate` preserves the YAML value expressions,
including `$$`, missing required variables and unresolved typed fields such as
ports and booleans. It skips service environment and label file resolution,
retains inactive profiles and unused resource declarations, and ignores service
arguments when rendering the full model. `--services` lists all declared
services and `-q` validates without rendering. Typed selectors such as
`--images`, `--hash` and `--environment` keep their usual profile, validation
and environment resolution rules. Use `--no-env-resolution` to skip the latter
where applicable. Explicit `--no-interpolate=false` restores ordinary loading.
`--lock-image-digests` uses the full untyped service list with this flag and
retains the image-reference validation required for digest resolution.

Wick renders the untyped configuration as JSON, including when requested as
`--format yaml` (JSON is valid YAML). Supported path and shorthand forms are
canonicalized offline, including included and inherited service definitions.
Full upstream schema validation and canonicalization of fields outside Wick's
supported subset remain incomplete. Combining `--no-normalize` with untyped
`--no-interpolate` rendering remains open.

| Expression | Behavior |
| --- | --- |
| `${X-default}`, `${X:-default}` | Use the fallback if X is unset, or with the colon, unset or empty. |
| `${X?message}`, `${X:?message}` | Fail on missing X, also on empty X with the colon. |
| `${X+alternate}`, `${X:+alternate}` | Use the alternate if X is set, also requiring a nonempty value with the colon. |

Defaults and alternates can nest, as in `${TAG:-${BRANCH:-latest}}`.
Only the selected branch expands. Wick never executes shell commands
during parsing. Bake still rejects HCL expression markers in its output.

### Service inputs

A service accepts `env_file: service.env` or a list of paths and mappings.
Paths resolve from the Compose file directory. Later files win, followed
by `environment` in mapping or list form. Standard files support comments,
`export`, quotes, multiline quoted strings, variable references and common
double-quoted escapes. Single quotes keep values literal. Use
`{path: app.env, format: raw}` to preserve text after the equals sign,
including quotes, dollar signs and inline comments. Only a missing file
is tolerated by `required: false`. Files shared across services are read
once per invocation and expanded independently.

Config normally includes resolved environment values and escapes dollars for
a subsequent Compose read. `config --no-env-resolution` retains service file
descriptors without reading those files. Project interpolation still runs.
Build, ps, down and config --services also skip service file reads.
Changing an effective variable triggers recreation on the next up. Editing
an overridden value leaves the container running.

### Command environment overrides

`compose run --env-from-file FILE -e KEY=VALUE SERVICE` reads regular dotenv
files relative to the invocation directory. Explicit `-e` assignments and
requested inherited values win, followed by the first definition across
ordered command files, then the service environment. Command files interpolate
using previously selected command values and earlier entries in the current
file. They have no implicit access to unrelated host or project inputs.
Missing or malformed files are rejected before container creation.

Both `run` and `exec` accept `-e KEY` to resolve a shell or project value.
For run an unresolved name leaves the service environment intact. For exec
it removes the inherited key from the exec process, as in Docker exec.
An explicit `KEY=` sets an empty value in both commands. All file and process
environment limits described below also apply to command overrides.

Use trusted project files. Ordinary variables can appear in config, build
output and staged launch settings. Use [runtime secrets](#runtime-secrets)
for credentials. Wick accepts UTF-8 regular files up to 256 KiB each, at
most 256 file references and 2 MiB of parsed file inputs per invocation.
Expansion has a 4 MiB budget and nesting is bounded to 16 levels.
Engine limits include 64 process environment entries.

Run the [environment probe](../src/wick/compose/env_test.py) against a disposable
pool with Alpine available.

```sh
python3 -B src/wick/compose/env_test.py "${DOCKER_HOST#unix://}"
```

## Keeping up with upstream

1. Run `zig build check` on each change. With dependencies cached this runs
   offline. The host Zig generator checks the SHA-256 of the local
   [Compose schema](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/schema/compose-spec.json)
   and emits project, service, mount, dependency, environment file, build and secret enums into Zig's build cache. It follows
   service allOf references. New fields default to unsupported. The generator
   covers field names only. Value validation, normalization and dependency
   checks stay explicit in model.zig. The client uses the pure Zig
   [zig-yaml scanner](https://git.jcollie.dev/jeff/zig-yaml/src/commit/c0c8822975b709f2eb1193c6206d8787b6a37ffd/src/Scanner.zig)
   pinned in build.zig.zon. Wick reads unexpanded YAML 1.2.2 events so
   parse.zig can budget alias expansion and distinguish plain scalars from
   quoted strings before applying Compose merges.
2. Run `zig build wick-compose-test` on each feature and Docker Compose
   upgrade. It prints the installed version, compares complete parsed JSON,
   compares service and image lines as multisets, checks quiet output and
   requires both CLIs to reject negative cases. Add fixtures for each supported
   syntax. Docker Compose 5.8.1 matched 33 projects
   and 28 invalid inputs. Keep checking the same release when changing Wick
   to distinguish regressions from reference changes.
3. Periodically run `zig build wick-compose-drift` with network access. The
   [Zig checker](../src/wick/compose_drift.zig) resolves upstream HEAD through
   GitHub, prints the immutable schema URL and digest and fails on any byte
   change. Review the changed JSON properties and prose changes, including
   [service semantics](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/05-services.md).
   Replace compose-spec.json from that URL, review LICENSE, update the pin
   and revision references and rerun both suites. The check never writes
   source files. Schema comparison cannot detect behavior-only changes.

## Building services

Register the [Wick builder](BUILDER.md) once and point DOCKER_HOST at a
Wick pool with an image store. Wick parses Compose and owns image selection,
build dependencies and container reconciliation. It runs the Docker CLI
Buildx plugin to transfer local contexts and execute a generated Bake graph.
The Docker Compose plugin is only used for differential testing.

```yaml
name: demo
services:
  base:
    build: ./base
  api:
    image: demo/api:dev
    build:
      context: ./api
      dockerfile: Dockerfile.dev
      args: {MODE: debug}
      additional_contexts: {foundation: "service:base"}
      tags: ["demo/api:local"]
```

Here `FROM foundation` in api/Dockerfile.dev uses the base target directly.
A `service:` link creates a build dependency. Only `depends_on` orders service
startup. With this example, `up` starts both services. Use multi-stage
Dockerfiles for intermediate stages that should have no service.

```sh
wick compose config --images
wick compose build --print api
wick compose build --check api
wick compose --dry-run build api
wick compose build --with-dependencies --build-arg MODE=test api
wick compose up -d
wick compose plan --build
wick compose up -d --build
wick compose up -d --no-build
```

- Config, build preview and `build --print` work offline. The JSON contains
  resolved arguments. Keep secrets out of build args. A real build needs the
  private Wick endpoint. Builder selection uses `build --builder NAME`,
  then BUILDX_BUILDER, then wick-native.
- `build [SERVICE...]` builds selected targets without changing containers.
  By default it selects all buildable services. Named targets always include
  linked build inputs. `--with-dependencies` adds transitive runtime
  dependencies. `--pull` refreshes base images and `--no-cache` bypasses
  cached steps. Repeat `--build-arg KEY=VALUE` to override YAML values. A bare
  `--build-arg KEY` takes its value from the project environment.
- `build --push` exports each selected service with an explicit `image:`
  to its registry, including additional build tags. Services without an
  explicit image still load locally, including linked build inputs. This
  matches Compose 5.8.1 `pkg/compose/build_bake.go`. `--push=false` restores
  local export, `--print` shows the target exporters, and `--check` exports
  nothing. Registry uploads use the existing BuildKit session and credentials.
  Registry-only tags permit DNS/IPv4 authorities and optional ports. Local
  image storage still accepts only Docker Hub and GitLab references.
  The disposable registry regression is `src/wick/harness/buildx_registry_test.py`.
- The hidden legacy `build --compress` flag accepts true and false, matching
  Compose 5.8.1. Both use the usual BuildKit context transfer and leave the
  Bake document unchanged. The disposable-engine regression is
  `src/wick/harness/compose_build_compress_test.py`.
- The hidden legacy `build --force-rm` flag accepts true and false, matching
  Compose 5.8.1. Both retain BuildKit's normal cleanup and cache behavior.
  The disposable-engine regression is
  `src/wick/harness/compose_build_force_rm_test.py`.
- The hidden legacy `build --no-rm` flag accepts true and false, matching
  Compose 5.8.1. BuildKit retains its normal cleanup and cache behavior for
  both values. Legacy intermediate containers are unavailable. The regression is
  `src/wick/harness/compose_build_no_rm_test.py`.
- `build --memory SIZE` (or `-m SIZE`) validates byte sizes as Compose 5.8.1
  does for its classic builder. Wick uses BuildKit, so the option leaves
  Bake output and build execution unchanged and does not impose a memory
  limit. The disposable-engine regression is
  `src/wick/harness/compose_build_memory_test.py`.
- `build --check` requests Dockerfile linting from BuildKit without running
  build steps or exporting service images. Dockerfile warnings and errors fail
  the command. Linked `service:` build contexts are currently unsupported in
  check mode because Wick materializes their dependency images before a solve.
  The worker must retain BuildKit build history for the lint result.
- `up -d` uses local images and builds missing buildable services directly,
  including services with an explicit image. This is Wick's local-first
  policy. It skips context reads and Buildx entirely on a local hit. Use
  `--build` after a source edit or set `pull_policy: build`. The other
  accepted policies are `missing` (`if_not_present`), `never` and `always`.
  Use `up --pull POLICY` or `run --pull POLICY` to override the selected
  services and dependencies. `always` refreshes explicit image references
  before reconciliation, so equal digests reuse running containers and
  changed digests trigger replacement. An explicit `--pull=missing` also
  tries a missing published buildable image before building it. A failed
  refresh can fall back to a local build when building is enabled.
  With `never`, a missing image needs an explicit build or prior load.
  `--no-build` requires an available image following any requested pull.
  A build without an image gets the project-service tag and is never pulled
  by startup. Time-based refresh policies remain unsupported.
- Preflight checks capacity, mounts and identity before the build. A preview
  reports pending refreshes or builds and a replan because output digests are unknown.
  After a successful load, Wick reads fresh digests and repeats preflight
  before removing anything. Equal digests and runtime settings keep running
  containers. A failed solve leaves existing containers running. Exported
  tags and cache from completed targets may remain. There is no multi-image
  transaction.
- Independent targets share one Bake invocation with `--parallel` as the
  jobs limit. Buildx 0.39.1 rejects a smaller jobs limit on linked targets.
  Wick counts each connected set as one job and batches independent sets
  when needed. The native BuildKit client currently executes targets serially;
  the global limit is an upper bound on target concurrency.

Local string and mapping contexts resolve from the Compose file directory.
Dockerfile paths resolve from their context. The mapping supports
`dockerfile` or `dockerfile_inline`, `target`, `args`, `labels`, `tags`,
`additional_contexts` (paths and service links), `pull`, `no_cache`,
[`secrets`](#build-secrets), `ssh`, `network: none` and a single linux/arm64 platform.
The parser rejects remote contexts, privileged builds and unsupported fields.
`build --ssh default` uses `SSH_AUTH_SOCK`. `--ssh ID=PATH` selects an
agent socket for all selected build targets. A service's `build.ssh` list
or mapping grants agents only to that service, including startup builds.
Relative file declarations resolve from the project directory, and CLI
paths resolve from the invoking directory. Repeated IDs use the last
source in a solve. `--print` exposes the Bake descriptors without opening
any socket. SSH mounts use the existing restricted BuildKit agent session.
Private key files and lists of key files remain unsupported. The disposable
agent and build regression is `src/wick/harness/compose_build_ssh_test.py`.
Only build trusted projects. Build inputs are readable by Buildx independently
of the engine's runtime bind permissions. Use .dockerignore where appropriate.

The [live build test](../src/wick/compose/build_test.py) needs a disposable pool
with at least two slots, a named builder and registry access. It leaves
randomly tagged images and builder cache. It checks a pinned Alpine base,
inline and alternate Dockerfiles, linked targets, aliases, changed files,
a failed rebuild, a CLI argument override and serial scheduling.

```sh
python3 -B src/wick/compose/build_test.py "${DOCKER_HOST#unix://}" wick-native
```

On Apple Silicon with ReleaseSafe, four service slots and a two-vCPU
builder, one run took 7 ms for an unchanged up, 348 ms for an unchanged
forced build and 2347 ms for an edited API including stop and restart.
These are individual client wall times with a warm builder and cached
Alpine layers. An idle CPU sample after the run was 0.1%. A prior sample
showed a core busy handling EOF on disconnected Buildx sockets. The
forwarder now reports write failure readiness on a write-only hangup so
libslirp can finish teardown.

## Cold application build and recovery

Use the [pinned builder kernel](BUILDER.md#one-time-setup), the streaming
guest kernel and an [empty ext4 seed](VOLUMES.md). Install Docker CLI and
Buildx with `docker-buildx` on PATH or in a system plugin directory.
The harness isolates HOME and DOCKER_CONFIG, including builder registration.
It downloads the pinned ARM64 BuildKit release and Alpine into disposable
storage. To reuse a downloaded release, append
`--archive /absolute/path/to/release.tar.gz`.

```sh
zig build wick-builder -Doptimize=ReleaseSafe
zig build wick-compose-stack -Dwick=true -Dtree=true -Dwick-volumes=true \
  -Dwick-nat=true -Dfs-root="$work/stage" -Doptimize=ReleaseSafe -- \
  --application zig-out/kernel-stream/Image "$work/empty.ext4" \
  zig-out/libexec/wick-builder zig-out/kernel-builder/Image
```

The [harness](../src/wick/compose/application_test.py) creates a 2 GiB sparse
builder disk, a separate copy of the seed and an empty image store.
The application profile builds the web image with a required secret.
The next Dockerfile step checks that the grant is gone. The application
receives a separate runtime secret. Editing a context file changes its
bind-mounted contents immediately. Only a rebuild changes the copy in
the image. Missing inputs and a malformed Dockerfile leave the running
services and HTTP endpoint intact.

After Compose teardown both VMs stop. A fresh application VM uses the
same store and volume disk with the builder offline and build secret
removed. The test checks the rebuilt file, HTTP response and the value
written by the non-root backend, then removes the named volume.
This covers clean shutdown and restart. Crash recovery remains untested.

## Build secrets

Define sources once, then grant each service its own build inputs. File
paths resolve from the Compose file directory. Environment sources name
variables exported to the Wick client. The example uses the Dockerfile
from [Build secrets](BUILDER.md#build-secrets).

```yaml
services:
  api:
    build:
      context: ./app
      secrets:
        - auth
        - source: package_token
          target: access
  worker:
    build: ./worker
secrets:
  auth:
    file: ./private/auth
  package_token:
    environment: PACKAGE_TOKEN
```

Only api gets the BuildKit IDs auth and access. The short form uses the
source key. A long-form target renames the ID. As in Docker Compose 5.8.1
`build --print`, uid, gid and mode are preserved in config. Set actual mount
permissions and paths on the Dockerfile RUN instruction. For inline
Dockerfiles use `$$TOKEN` to pass `$TOKEN` to the shell. Braced HCL
expressions remain unsupported.

Wick checks selected grants before the first solve. It rejects undefined
sources, conflicting IDs, missing environment variables and non-file paths.
Each build accepts up to 64 grants. Config, dry runs, build --print and
cached startup can run without the source values. Output can contain source
paths and variable names. External secret drivers remain unsupported.
See the [Compose build specification](https://docs.docker.com/reference/compose-file/build/#secrets).

## Runtime secrets

A Wick service pool with [PIPE](DETACHED.md) accepts runtime grants from
`wick run` and `wick compose up`. Build and runtime grants are independent.
A service only receives the sources it explicitly requests.

```yaml
services:
  api:
    image: alpine
    command: ["sleep", "300"]
    secrets:
      - token
      - source: credential
        target: key
        uid: "65534"
        gid: "65534"
        mode: 0400
    x-wick-secret-env:
      API_TOKEN: token
secrets:
  token:
    environment: HOST_TOKEN
  credential:
    file: ../private/key
```

Compose `environment` names an input in the client's environment. Relative
file inputs resolve from the Compose file directory. Standard service grants
create files on a private read-only tmpfs under `/run/secrets`. The example
creates `/run/secrets/token` and `/run/secrets/key`. Targets accept a single
filename or its full path in that directory. Defaults are uid and gid 0,
mode 0444. The default UID without an image or service user is 65534. Set the owner appropriately for
0400. The mount covers any image content in that directory.

`x-wick-secret-env` is a Wick extension mapping container variable names
to top-level secrets. Omit it for file-only delivery. Both input methods
work for either destination. Environment values cannot contain NUL.
They are visible to the application, its children and subsequent exec
sessions. An explicit exec environment can override them. Container inspect
reports the configured environment in `Config.Env` without the
guest-injected runtime secret variables. Prefer files
when possible. Only grant secrets to trusted images and commands. They
can print or copy anything they can read.

For the same grants with the direct client, run

```sh
wick run --rm --network none \
  --secret id=token,env=HOST_TOKEN \
  --secret id=key,src=../private/key,uid=65534,gid=65534,mode=0400 \
  --secret id=token,env=HOST_TOKEN,type=env,target=API_TOKEN \
  alpine sh -ec 'test -s /run/secrets/key && test -n "$API_TOKEN"'
```

The direct client's default delivery is `type=mount`. File inputs preserve
binary bytes and trailing newlines. Each container accepts up to 16 grants
and 14 KiB total including target names and 14 bytes per grant. Existing
limits on process environment entries still apply. A volume cannot overlap
the secret directory. Use a trusted local Wick socket. Values travel in the
create request and guest memory. The launch file, config hash, plan and
inspect output omit values. The project model can show source paths,
variable names and targets. Keep input files outside build contexts and
shared project mounts.

Only create steps read inputs. Wick checks every selected runtime source
before pulling or tearing down containers, after any requested builds.
Changes to source paths or grant settings trigger reconciliation. To rotate
contents at the same source use `wick compose up -d --force-recreate`.
This replaces all project services in the current file. Missing inputs
do not block config, planning, reuse, ps or down.

Run the [runtime probe](../src/wick/harness/runtime_secrets_test.py) on a disposable
PIPE pool with at least two free slots and Alpine available.

```sh
python3 -B src/wick/harness/runtime_secrets_test.py "${DOCKER_HOST#unix://}" --stage "$stage"
```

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
   Add `?images=ref,ref` to request local manifest digests. Validated [Docker Hub references](IMAGES.md)
   include namespaces and SHA-256 selectors. Slot metadata owns its strings.
   Container names follow `project-service-number`. List and inspect expose
   project, service, container number and Wick's configuration hash as
   Compose labels.
2. The pure planner checks the whole project against the snapshot. It hashes
   effective create settings with sorted environment entries. A running service
   with equal settings and local digest is retained. Missing pulls are deduplicated
   and run before any removal. Replacements reuse the freed slot. Wick retains
   named volumes across `down` and leaves unlisted services alone.
3. Execution uses Engine API v1.52 create, start, wait, stop, restart and delete. Full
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
   the prior container. Health barriers apply only to explicit dependencies. There
   is no cross-client transaction and a snapshot can become stale.

The [pool](DETACHED.md#configurable-service-pool) supports 1 to 1000 slots,
up to 128 distinct image bases,
up to eight private bridges, [local TCP and UDP ports](#local-tcp-and-udp-ports) and up to eight mounts per service. Projects sharing a bridge must agree on its name and have distinct service aliases. Service names must be DNS labels, container
names at most 64 bytes and resolved volume names at most 255 bytes. Only the selected local tag is compared. Remote tag
updates require a separate pull. Pool transfers run on a separate worker. Concurrent image
mutations can return 409. Managed container identity is session-local. Image and volume
stores persist when the same paths are reused.

## Hardware acceptance

Use a disposable ext4 seed prepared as in [VOLUMES.md](VOLUMES.md).
The test copies the seed, authorizes a fresh source directory and creates
its own store. It requires Docker CLI, a network connection for Alpine and
the pinned ARM64 guest kernel.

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

The pool regression boots `pair`, `slots=2`, `slots=1` and a dedicated
`slots=3` writable project for the mount checks. The single-slot boot rejects the two-service project before creating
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

Without service arguments, `wick compose pull` and `wick compose up` pull
distinct images concurrently. The default is four. Use `--parallel 2` to
limit concurrency to two or `--parallel -1` for the maximum of eight.
`COMPOSE_PARALLEL_LIMIT` supplies the limit from the shell, project `.env`
or explicit `--env-file` unless the root flag is present. Nonpositive
limits select the bounded maximum.
Compose v5.8.1 registers hidden legacy booleans on `build` and `pull`.
`build --parallel[=true|false]` is accepted silently. Pull's `--parallel`
and `--no-parallel` emit one deprecation warning per spelling, regardless
of the supplied boolean. All leave scheduling governed by the root limit.
See [build.go](https://github.com/docker/compose/blob/v5.8.1/cmd/compose/build.go),
[pull.go](https://github.com/docker/compose/blob/v5.8.1/cmd/compose/pull.go)
and [compose.go](https://github.com/docker/compose/blob/v5.8.1/cmd/compose/compose.go).
With explicit services, pulls run sequentially,
including dependencies.
On pull failure Wick stops scheduling new pulls and waits for active requests
before returning, unless `pull --ignore-pull-failures` was requested.
During `up`, engines advertising `eager_images` can prepare verified image
bases after a build or pull and while other services start or wait for health.
The client uses spare parallel lanes and free slots, deduplicates references,
and joins workers before exclusive mount reservations and rollback.
`--parallel 1`, dry runs and older engines skip this optimization.
The internal `POST /wick/prepare` accepts a local image reference only.
A hidden slot pins the digest during extraction, using the same guest lock
and completion marker as startup. It never runs an image command or mounts
service volumes. The engine limits concurrent preparation by guest CPU count.
Busy or failed attempts fall back to normal startup.

Container changes wait for successful pulls. Independent create/start pairs
also respect `--parallel` and the session slot count. Mounted containers
reserve their resources one at a time, then start while later containers
are being created. Services using the same named volume or image start in
separate batches. Dependency and health gates still apply. Teardown stays serial.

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

### Image digest resolution and locks

`wick compose config --resolve-image-digests` renders the full normalized project
with selected service images pinned to registry digests. The default for digest
resolution is YAML, with `--format json` available. It retains service commands,
dependencies, builds, networks and volumes. Resource selectors bypass digest
resolution, and quiet validation still resolves images. Both digest flags accept
explicit booleans, with the last occurrence taking effect for each flag.

`wick compose config --lock-image-digests` writes a service-only YAML override.
Use `--format json` for JSON or `-o FILE` to save the lock. Active profiles and
selected services determine the override. Tagged image names are resolved to
registry manifest or index digests, repeated references share a lookup, and
already pinned images and build-only services need no registry request.
The Engine v1.52 `DistributionInspect` route fetches only the manifest root
from Docker Hub or GitLab.com. Platform inventory is currently empty and other
registries remain unsupported by the local engine. A failed lookup leaves the
output destination untouched. The lock can be supplied as a second Compose file.
Compose jobs, pre-start hooks, image mounts, raw config and OCI application publishing
remain unsupported. See Compose 5.8.1 `cmd/compose/config.go` and `cmd/compose/publish.go`.

Run `python3 -B src/wick/harness/compose_lock_image_digests_test.py zig-out/bin/wick`
with Docker Compose 5.8.1 to compare the override against a disposable socket.

### Cgroup parent

Service `cgroup_parent` accepts the same managed-pool cgroupfs paths as
[container create and run](DETACHED.md). It is preserved in config, included
in the service hash and sent on up and one-off run. Changes recreate
the targeted service. Explicit cgroup namespace selection remains unsupported.

### Build attestations

Compose v5.8.1 `cmd/compose/build.go` and `internal/build/bake.go` accept
`build --sbom VALUE` and `--provenance VALUE` (including `false`),
with a separate YAML `build.sbom` and `build.provenance` per service.
`build --print` shows YAML attestations and the chosen exporter. CLI
attestation overrides take effect during the solve, matching upstream.
Use `build --push --sbom=true` with an explicit service image to publish
an attested image to a registry. Services without an explicit image
retain the classic local-load default and cannot retain enabled
attestations. `--sbom=false --provenance=false` permits classic local
loading, including overriding YAML settings. Startup builds also use
YAML attestation settings. Local image inspect and save do not expose
attestations from a registry index. See [Build attestations](BUILDER.md#build-attestations)
for the shared BuildKit behavior and registry fixture.
