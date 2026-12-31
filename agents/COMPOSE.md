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
IDs returned by the reconciliation. `up --watch` (`-w`) starts with watching
enabled. Pausing watch leaves log followers active. Docker Desktop-specific
links and footer positioning are outside Wick's local terminal workflow. See Compose v5.8.1 `cmd/compose/up.go`,
`pkg/compose/up.go`, `cmd/formatter/shortcut.go`, and
`pkg/utils/stringutils.go`.
Run `python3 -B src/wick/harness/compose_menu_test.py PATH_TO_WICK` for
PTY and disposable socket coverage of menu selection, detach, terminal
restoration, a restart rule and both watch flag spellings. Add `--runtime`
with a signed runtime to verify rebuild log reattachment, ID replacement,
unchanged startup, detach, graceful shutdown and down.

Use `create` or `up --no-start` to create containers without starting them. Repeating it
keeps matching containers, including running ones. Use `start` or a normal
`up` to start the created containers. Creation skips readiness waits,
dependency health gates, foreground logs and watch. Replacements can still
stop and remove old containers. Local `up` has no confirmation prompts, so
`--yes` and `-y` require no additional action.

Use `scale web=3 worker=0` to reconcile selected services without building
or following logs. Use `--no-deps` to omit dependencies and `--dry-run`
to preview the changes. Replica counts are bounded by pool capacity and
apply to this invocation. See Compose v5.8.1 `cmd/compose/scale.go`
and `pkg/compose/scale.go`.

Use `up --attach web --attach worker` to restrict foreground logs to
those services, including every replica. The flags accept one service
name each. An explicit attachment must belong to the selected runtime
project, including dependencies. Startup still reconciles the entire
selected project. When no startup services are named, the session follows
only the attached services and returns when those followers finish.
With explicit startup service targets, Wick also follows hidden targets
internally for lifecycle observation. Ctrl+C uses the ordinary foreground
shutdown. The flag conflicts with `--detach` and `--wait`. It works with `--watch`.
With explicit startup services, `--attach-dependencies` includes their dependency logs, and conflicts with
`--attach`. Repeat `--no-attach SERVICE` to hide service output while preserving
startup and shutdown selection. Set `attach: false` on a service to hide
its logs by default, including with `--attach-dependencies`. Explicit
`--attach SERVICE` overrides the YAML setting and `--no-attach SERVICE`
takes precedence over both. The setting leaves `compose logs` and
`compose attach` available.

`compose config` preserves other logging drivers and storage options, including
sizes beyond the guest budget. In `logging.options` and `storage_opt`, integers
become strings and null becomes an empty string. Quote boolean text such as
`"true"`. Launch rejects unsupported drivers and options before creation.

Set `logging.driver: none` to disable log storage. Direct attachment
and foreground `up` can still receive live output. Output emitted before
the follower connects cannot be replayed. Requests for `logs` on a
service with logging disabled fail.

For bounded history, use `local` or `json-file` (the default).

```yaml
services:
  web:
    image: alpine
    logging:
      driver: local
      options:
        max-size: 8k
        max-file: "3"
        mode: blocking
        compress: "false"
```

These drivers share Wick's [in-memory history](DETACHED.md#docker-logs).
Rotation counts payload bytes. The example retains the current 8 KiB
segment and up to two earlier segments. The engine's existing 64 KiB
and 4,096-fragment ceilings still apply. Both drivers accept explicit
`mode: blocking` and `compress: "false"`. Wick writes synchronously to
uncompressed memory. Launch rejects non-blocking delivery, compression,
remote logging drivers and other driver options. Override files merge options unless they change the driver.

`attach --dry-run` selects a running replica and then reports that interactive
attachment is unavailable in dry-run mode, even with `--no-stdin`.
Use `wick compose attach SERVICE` for a running service replica, optionally
selecting it with `--index` and overriding the terminal escape with
`--detach-keys`. The command shares Docker attach stream selection,
`--no-stdin` and `--sig-proxy`. Service `tty: true` and `stdin_open: true`
permit interactive terminal attachment. Manual restarts and automatic retries
allocate a fresh terminal or pipe. A manual restart preserves the container ID,
closes the previous attachment and reports the old exit status to process waiters.
Attach again to interact with the replacement process. Compose run supports CLI terminal
allocation. A running service with `stdin_open: true` also accepts pipe input
without a TTY. Use `--no-stdin` for output alone.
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
Each dependency condition also gets a separate timeout window across
its replicas, even without `--wait`.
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
Watch sessions use the same exit handling. Dependency gates finish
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
hide progress. `none` is an alias for `quiet`. Redirected stdout defaults to
plain output. Use `--progress=tty` to force the live renderer through a pipe.
Set `COMPOSE_PROGRESS` in the process environment to select a default.
The last progress flag wins. An empty value selects automatic display. The percentage tracks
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
enabled also removes one-offs of selected services. They follow their service
in reverse dependency order, using its stop grace period and pre-stop hooks.
Teardown handles remaining orphans last. The original service is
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
(down). Create uses the same orphan policy as up with `--no-start`.
Kill reads the same removal default and accepts it alongside
`COMPOSE_IGNORE_ORPHANS`. It only sends signals and never deletes containers.
With `down --rmi`, orphan cleanup also selects project-labeled images
for services absent from the full project. A stop or delete that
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

`wick compose push [SERVICE...]` publishes local tags for services with both
`build` and an explicit `image`. It also publishes `build.tags`, once per
distinct tag. Preview the selection offline with `--dry-run`. Use
`--include-deps` for dependencies, `-q` or `--quiet` to suppress success
messages and `--ignore-missing` to skip absent local tags. The deprecated
`--ignore-push-failures` continues after other push failures as well.

The managed Engine uploads a single local platform manifest to Docker Hub
or GitLab using Docker config credentials. It verifies cached blobs and
requires same-repository HTTPS uploads. Tags are sent sequentially and a
later failure leaves earlier publications in place. Use `build --push` for
multi-platform output and attestations. The disposable Engine test and
registry protocol fixtures exercise selection and upload ordering offline.
Live registry publication remains unverified.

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
the selected project on SIGINT or SIGTERM. Watch actions appear alongside
service logs even with redirected output or `--menu=false`. Use `--attach`,
`--no-attach` and `--attach-dependencies` to select output. Hidden services
remain observable for `--exit-code-from` and abort handling. `--no-recreate`
preserves existing containers at startup. A later rebuild replaces the
affected replicas and reconnects log streams by container ID.
Repeated lifecycle booleans use the final value. For example,
`up -w --watch=false` starts an ordinary foreground session.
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
restart for the same service. A matched sync+exec rule still runs once per
replica after the batch. Rebuild rules require a build context and reject
`up --watch --no-build`. Initial sync uploads matching files at startup and
after replacement without running hooks or deleting unknown files.
It skips Dockerfile, custom Dockerfile names and standard Compose project
and override filenames. Later edits to these files remain observable.

Legacy `x-develop` and `x-initialSync` are promoted before file merging.
When both forms appear, legacy rules come first and an explicit
`initial_sync` takes precedence. Sync rules already covered by a bind
mount are skipped, as are nested bind sources under a watched directory.
Hook command, user, working directory and environment use Wick's regular
noninteractive exec restrictions. Privileged hooks fail before startup.

The macOS FSEvents callback wakes the CLI through a pipe. The CLI rescans
affected rules, comparing inode, size, mtime and ctime. It applies build
context .dockerignore and rule filters independently. A rule negation
cannot undo a .dockerignore exclusion. Watch skips .git, .idea, editor
temporary files, Go umask probes and symlinks. For display, `config` resolves
the first symlink in a Watch path. Live Watch checks the original source
and rejects symlink roots. The CLI sends regular files and matching
subdirectories, including empty ones, through the bounded private
`wick-watch/archive` route. It applies permission bits and whole-second modification times after
writing children. Pre-epoch times clamp to zero. Directory timestamp
changes alone do not trigger actions. The watched root's
mode, ownership and timestamps are not mirrored. The private DELETE routes
`wick-watch-file` and `wick-watch-dir` remove individual files and empty
directories child first, preserving directories with guest-created contents.
Renames appear as deletion and creation.
Limits are 128 rules, 65,536 directory entries and 8 MiB of file names per
rule, 40 levels of source directories and 512 MiB per file. Files too
large for one 16 MiB archive use a private chunked upload. The Engine
spools one file in an unlinked temporary file, then transfers it in
128 KiB frames. The guest stages the stream under /bases and atomically
replaces the destination after validating the length and metadata. Allow
space for the upload on the host and for two copies in the guest during
replacement, in addition to any previous file.
Watch scans and transfers run serially. Changes during work trigger another
batch. A failed batch is reported and the session stays available for edits.
Use `--quiet` to hide build output. A rebuild prunes dangling images
with matching project and rebuilt service labels by default. Use
`watch --prune=false` to retain them. Older engines without scoped
pruning skip this cleanup.

Run `python3 -B src/wick/harness/compose_watch_sync_test.py zig-out/bin/wick`
to exercise filesystem events and large transfers on a disposable socket.
Run `zig build wick-compose-test` to compare normalized projects and invalid
rules, then `python3 -B src/wick/harness/compose_watch_test.py zig-out/bin/wick`
with the signed runtime for all five actions, excludes, atomic saves,
deletions, hook environment, scaled services, rebuild and interruption.

## Verified scope

Use YAML or JSON in each [Compose file](#project-overrides).
Project name precedence is `-p`, `COMPOSE_PROJECT_NAME`, the last declared
`name`, then the project directory name. Wick emits JSON by default. It also
supports `--services`, `--images` and `--quiet`. A successful check means the
configuration fits this parser's subset. It says nothing about image availability
or runtime support.

Services require `image`, [`build`](#building-services), or both. Supported forms include string and list commands and entrypoints,
[environment files and interpolation](#environment-files-and-interpolation),
short or long dependencies, the implicit or [named default network](#named-default-networks-and-extra-hosts) and `network_mode: none`. Wick also accepts absolute working
directories, short TCP and UDP port mappings and [short and long mounts](#service-mounts).
Relative sources resolve against the project directory, which defaults to the first file’s directory. The managed engine opens
requested bind sources on demand. The configuration command never grants access. The parser treats non-null scalars as
text. Use quoted strings for values subject to YAML type conversion. Unknown project or service keys are rejected.
YAML documents separated by `---` merge in stream order before the next
file. Anchors are local to a document. Includes and external service
definitions can also contain several documents.
After interpolation, includes and merges, each command validates the fields it uses.

- `ps`, `logs` and `exec` match the selected project and services against the
  engine snapshot. A changed `container_name` cannot hide an existing container.
- `start`, `stop`, `restart` and `down` use existing container IDs and retain
  dependency ordering and shutdown settings. `down -v` also validates mounts.
- `build` and `pull` check their image and build inputs independently of
  runtime settings. Config list flags validate the requested resource category.
- Published ports accept fixed and dynamic TCP and UDP bindings in short and long form.
  Long form preserves `name` and `app_protocol`. Both `host` and `ingress`
  publish locally. The protocol participates in port conflict checks.
- Services may request `isolation: default`, `ipc: private`, `uts: private`, `privileged: false`
  and `security_opt: [no-new-privileges]`. The latter also accepts
  `no-new-privileges=true` and `no-new-privileges:true`. Wick already
  enforces these settings. [IPC sharing](#service-ipc-sharing) requires an explicit grant.
  Config preserves platform-specific users, groups, capabilities, device
  mappings, cgroup device rules, security options, namespace modes,
  isolation and sysctls, including settings intended for another Engine.
  A `uts: service:db` reference adds a dependency in normalized config
  even though the guest requires a private UTS namespace.
  This also applies to service hashes and inherited pre-start settings.
  Rendering a project grants no host access. Wick validates guest policy
  before `create`, `up` or `run` contacts the Engine. Host IPC, shared UTS
  namespaces, privileged services and overrides that disable security
  restrictions are rejected at launch.
- `cgroup: host` and `userns_mode: host` select the Linux guest's existing
  cgroup and user namespaces. Service resource limits and non-root user
  checks still apply. Use `cgroup: private` for a view rooted at the
  container cgroup. Private user namespaces remain unsupported.
- `devices` accepts short and long mappings for `/dev/null`, `/dev/zero`,
  `/dev/random`, `/dev/urandom` and `/dev/tty`. Use the same source and
  target, with default or explicit `rwm` permissions. For example,
  `devices: [/dev/null]` and `device_cgroup_rules: ["c 1:3 rwm"]` describe
  a node Wick already provides. Only exact character rules for these five
  nodes are supported. Wildcards, additional devices and remapping fail.
  These declarations grant no additional privileges.
- Service `annotations` accept lists or maps. Wick stores up to 128 entries
  and 4 KiB of encoded metadata in `HostConfig.Annotations` for services
  and one-off runs. Annotations do not change guest behavior.
Limits include 16 input files, 64 YAML documents, 256 KiB and 8,192 parser events.
Nesting is limited to 16 levels and the merged project to 128 services.
The YAML scanner reads a whole file before emitting events. It has a separate
32 MiB scratch limit per file, released before parsing the next file.

Wick splits scalar `command` and `entrypoint` into arguments. Use lists for
exact argument boundaries. Empty strings and empty lists clear image defaults.
Omission or null preserves inheritance, subject to the image command being
cleared when overriding the entrypoint. As in Compose 5.8.1, scalar
commands, hooks, Watch exec and `run --entrypoint` stop at the first unquoted
`|`, `&`, `;`, `<` or `>`. For example, `echo first && echo second` runs only
`echo first`. Unquoted numeric redirect prefixes such as `2>` are omitted.
Backslash escapes include `\t` and `\n` outside single quotes. Backticks and
`$(...)` group text into literal arguments. The parser never executes them.
Invoke a shell explicitly for pipelines or expansion.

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

Aliases use the most recent preceding anchor in the same YAML document.
Scalar mapping keys can define anchors or reference string aliases. Wick
rejects recursive references, collection keys and cross-document aliases.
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
| Service `use_api_socket: true` | Grants writable [engine control](MONITORING.md#engine-control) across projects. Requires a managed engine with socket forwarding. |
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

## Service IPC sharing

Set `ipc: shareable` on one service and `ipc: service:db` on another to
share System V IPC and the same memory-backed `/dev/shm` filesystem.

```yaml
services:
  db:
    image: alpine
    command: [sleep, "300"]
    ipc: shareable
    shm_size: 8m
  reader:
    image: alpine
    command: [sleep, "300"]
    ipc: service:db
```

The reader gains a startup dependency on the database. Both services
must trust each other. The database sets the shared memory size, which
defaults to 64 MiB. Private IPC remains the default for other services.
By default each service retains a separate PID namespace and filesystem outside
`/dev/shm`.

Use a managed pool with a target in the same project. IPC joins using `service:` select replica 1. To
share both loopback and IPC, set `network_mode: service:db` alongside
`ipc: service:db` on the reader. All namespace joins must target the
same service. Add `pid: service:db` only if the reader also needs
process visibility.
When the target exits, the guest stops
its IPC sidecars. Use `up -d` to recreate them. The three-slot Compose
stack regression checks IPC identity, file visibility and cleanup.

Run `python3 src/wick/harness/compose_namespaces_test.py /opt/homebrew/bin/wick`
on macOS to check two sidecars against the same service. The IPC sidecar
writes through a `pre_start` hook. The network sidecar reaches the service
over loopback. Each must remain isolated from the other shared resource.
The test then grants both to one sidecar and its hook and checks PID
isolation. A separate PID-sharing pair exercises staged creation,
out-of-order start rejection and replacement of the target. The VM
checks all seven combinations of PID, network and IPC joins against
Linux namespace IDs.

## Service network sharing

Use `network_mode: service:web` for a sidecar that needs the same
loopback interface, routes and IP addresses as `web`. For example,

```yaml
services:
  web:
    image: busybox:1.37
    command: [httpd, -f, -p, "127.0.0.1:8080"]
  probe:
    image: busybox:1.37
    network_mode: service:web
    command: [sleep, "120"]
```

Compose adds a startup dependency. An explicit dependency condition
takes precedence. Publish ports and configure networks on the target.
The sidecar has a separate mount namespace and no additional
bridge endpoint. Only use this with mutually trusted services since
each can reach listeners bound to loopback.

Wick requires a managed pool, a same-project target,
and a private PID namespace on the target. Host network targets, nested joins,
`NET_ADMIN`, privileged exec in the sidecar and separate sidecar network
configuration are unsupported. The guest terminates the sidecar when
the target exits. Run `up -d` again to recreate it. Inspection reports
`container:<full target ID>`. The VM regression is in
`src/wick/harness/network_test.py`.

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
have a private PID namespace and the same project identity.
With a scaled owner, `service:` joins for PID, network and IPC select replica 1.
Adding a second replica leaves running sidecars in place. Replacing
replica 1 recreates selected sidecars. See Compose v5.8.1
`pkg/compose/service_containers.go`, `resolveServiceReferences`.
Chains, completed owners and removing the dependency with `--no-deps`
are unsupported.

To join a specific existing replica, use `container:` with its name,
12-character ID or full ID. For example, after starting two replicas
of `api` in project `demo`, set `network_mode: container:demo-api-2`
on the sidecar. The same syntax works for `pid` and `ipc`. IPC still
requires `ipc: shareable` on the target. All three joins must select
the same container. Wick resolves the target in the managed project
snapshot and pins its full ID during creation. An explicit reference
adds no startup dependency. Start the target first and rerun `up` for
the sidecar after replacing it. One-off and foreign targets are refused.

Both `compose create` and `compose up --no-start` can stage the pair.
Creation records the target container ID. Run `compose start` to start
the target before the sidecar. Starting the sidecar directly fails if
that target is stopped or has been replaced.

The services share Linux process visibility. The owner remains PID 1.
Mounts, root filesystems and resource accounting stay separate.
The sidecar can also join the same target's network namespace with
`network_mode: service:api` and IPC namespace with `ipc: service:api`
if the target declares `ipc: shareable`. Omitted joins remain private. Use sharing only among mutually trusted services. Linux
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
`cap_add`. In `cap_drop`, use any Linux 6.12 capability name or `ALL`.
Names are case-insensitive and accept the `CAP_` prefix except for `ALL`.
For example, `cap_drop: [CHOWN, SETFCAP]` removes those two grants from
image initialization and inherited exec processes. `ALL` disables implicit
image initialization privileges while retaining explicit additions.
Wick rejects a named capability in both lists at launch. Changes to the
effective lists participate in the service configuration hash.

One-off runs accept repeated `--cap-add NAME` and `--cap-drop NAME` flags.
An explicit addition cancels a matching service drop. Named command-line
drops then remove matching additions, regardless of flag order. For example,
`wick compose run --rm --cap-drop SYS_NICE app true` keeps NET_ADMIN
from the example above. The temporary flags neither change the service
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
reject UID zero at launch. A private PID namespace permits primary group zero from the image account
or an explicit group zero (e.g. `1000:0` or `1000:root`). This grants group permissions on files
accessible to the container. Shared PID modes still reject group zero, as do named aliases for GID zero. Unknown accounts fail during guest setup with
exit 126. Probes and restarts reuse the resolved service IDs.

Set `init: true` for a managed image with a private PID namespace.
Wick runs a small init as PID 1. It forwards catchable termination signals
to the application, reaps orphaned children and reports the application's
exit status. Allow at least two PID slots plus room for any subprocesses
and exec commands. Omit `init` or set it to false to run the application
directly.

Service `sysctls` accepts a mapping or a list of `key=value` strings.
Wick applies these settings before entering the image, only in a fresh
network namespace. Launch rejects sysctls with host networking or
`network_mode: service:...` and rejects keys outside the supported set. Supported
keys are `net.core.somaxconn` (1–65535) and these `net.ipv4` settings

- `tcp_keepalive_time`, `tcp_keepalive_intvl`, and `tcp_fin_timeout` (1–32767 seconds)
- `tcp_keepalive_probes` (1–127)
- `tcp_syn_retries` (1–127), `tcp_synack_retries` and `tcp_retries2` (0–127)
- `tcp_max_syn_backlog` (1–65535) and `tcp_tw_reuse` (0–2)
- `tcp_slow_start_after_idle` and `ip_nonlocal_bind` (0 or 1)
- `ip_local_port_range` (two ascending, space-separated ports from 1 to 65535)
- `ip_unprivileged_port_start` (0–65535, default 0)

For example, set `net.ipv4.ip_local_port_range: "40000 65535"` to
select ephemeral ports. An explicit unprivileged port threshold must
be at or below the range start. Wick applies the range before raising
the threshold. A failed kernel write stops the launch.

Use `group_add: ["1000", staff]` for supplementary groups in a private
PID namespace. Each group must be a nonzero numeric GID or an image group
name resolving to a nonzero GID. Wick accepts up to 16 entries with a
combined 1 KiB limit including terminators. Duplicate names fail validation.
Different names resolving to the same GID share one membership. Group
grants apply to the service and its exec commands, including user overrides.
They do not grant access to additional host paths.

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
or the guest host PID namespace. Ordinary exec clears capabilities, retains only
explicit supplementary groups and applies no-new-privileges and seccomp. UID zero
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
The 255-byte limit applies to the final volume name including the project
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

Raw config preserves `x-` extensions in `ipam` and its pool entries.
Typed config and address allocation ignore those extensions.
Each Compose bridge accepts one IPv4 subnet with the default IPAM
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
          ip_range: 172.20.0.64/26
          aux_addresses: {router: 172.20.0.64}
```

The gateway defaults to the first usable address. The allocator excludes the
network, gateway, broadcast, static requests, auxiliary reservations and
existing allocations. Here the first dynamic address is 172.20.0.65.
The optional `ip_range` restricts dynamic allocations to a CIDR inside
the subnet. Static addresses may be outside this range. Wick accepts up
to 128 combined static and auxiliary reservations. Network inspection
reports the parent subnet, gateway, dynamic range and named auxiliary
addresses when present.
One-off `run` and `pre_start` containers request the configured IPv4,
MAC and link-local addresses even without `--use-aliases`. A conflicting
reservation prevents creation. Dynamic allocation skips addresses used
by init hooks, which can reuse an address in successive steps.
A stopped container retains its IPv4 lease until removal. Remove the project
before changing the subnet. IPv4 prefixes /8 through /30 are supported.
Wick rejects loopback, its internal routing range, multicast and reserved
high addresses. Up to eight bridges can mix custom and automatic addressing.
Custom subnets must be disjoint. Each bridge has separate reservations
and leases. DNS aliases resolve on a shared bridge, and the primary bridge
supplies the default gateway for services with egress. Multiple subnets
on one bridge and custom IPAM drivers remain unsupported at launch.

For a persistent user-created bridge use `wick network create --subnet
172.20.0.0/24 --gateway 172.20.0.1 lab`, then `wick run --rm --name demo
--network lab --ip 172.20.0.2 busybox:1.37 ip addr`. Inspect addresses with
`wick network inspect lab` and remove the unused bridge with `wick network rm lab`.
The disposable test is `python3 src/wick/harness/ipam_test.py /opt/homebrew/bin/wick`.

## Link-local addresses and IPv6 configuration

Use `link_local_ips: [169.254.5.6, 169.254.5.7]` under a service network.
Wick adds up to eight static IPv4 addresses on one interface, alongside
the normal bridge address. Put peers on the same bridge with distinct
addresses between 169.254.1.0 and 169.254.254.255. Wick reserves addresses
per bridge and rejects overlap with a custom IPv4 pool. Use one replica.
Container inspection lists the addresses under `IPAMConfig.LinkLocalIPs`.

For offline inspection, `config` also accepts `ipv6_address`, IPv6 link-local
addresses and `enable_ipv6: true`. It preserves custom network and IPAM
drivers, multiple pools per address family and string-valued `ipam.options`.
Network and endpoint `driver_opts` accept strings and numbers. Compose
renders the numbers as strings. Address pools are driver metadata during
inspection. Startup validates IPv4 ranges, requires a bridge with default
IPAM, and rejects IPv6 settings and nonempty IPAM driver options.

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
Each service chooses a gateway bridge for default traffic and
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
For services and builds, a single list entry can supply multiple addresses,
for example `"dev.test=192.0.2.8,192.0.2.9,[::1]"`. Mapping values use a
YAML sequence for multiple addresses. A comma in a mapping string stays
literal. Offline config preserves arbitrary address text. Launch and build
require valid addresses or `host-gateway`.
When combining files, Compose compares list entries before normalizing
separators and IPv6 brackets. Use the same spelling in each file to
avoid duplicate records. Wick writes up to 64 entries into a 4096-byte guest `/etc/hosts` including
localhost records on each launch. Mounts masking this file are rejected.
IPv6 entries provide name lookup only. The private bridge routes IPv4.
`host-gateway` requires that bridge and resolves to its gateway (normally 10.74.0.1). A live Alpine
probe could reach the other project's HTTP service but could not reach a
listener bound to 127.0.0.1 on the Mac. Mac loopback forwarding remains disabled.

### Bridge priorities

Network attachment priorities must be YAML numbers. Compose truncates
fractions toward zero for typed output and launch. Raw config preserves
the fraction. Quote numeric aliases and interface names to keep them
strings. Config omits empty addresses, interface names and alias lists
from typed output. Launch validates address syntax and bridge support.

Use `gw_priority` to choose the default gateway on a service with multiple
bridges. Wick selects the highest value among non-internal bridges,
breaking ties by descending `priority` and then by bridge order. Two
services on the same bridges can use different gateways. One-off runs
and init hooks also select their gateway independently. The selection
controls the default route, `host-gateway` records and published ports.
Inspect each endpoint’s `GwPriority` to see the configured value. DNS aliases
and interface names keep their bridge assignments.

Set `com.docker.network.bridge.host_binding_ipv4` under a bridge's
`driver_opts` to default its published ports to `127.0.0.1` or `0.0.0.0`.
Wick uses the gateway bridge for each service. An explicit host address
on a port takes precedence, including for `run --publish`. Without a
bridge default or explicit address, ports bind to all IPv4 interfaces.
Native bridges retain the default for containers joining an attachable
network. Network inspection reports it in `Options`, and `alpha generate`
restores it under `driver_opts`.

Use `interface_name` on a service network to name the guest interface.
The endpoint's `driver_opts` also accepts `com.docker.network.endpoint.ifname`.
If both are present, their names must match. Other driver options fail
validation.
Names accept letters, digits, dots, underscores and hyphens up to 15 bytes
(13 with custom IPAM or link-local addresses). Loopback and other lanes' `svc0` through `svc7`
names are reserved. Unnamed interfaces keep their `svcN` names.

A service-level `mac_address` applies to the highest `priority` network,
breaking ties by network key. Each attachment can also specify its address.
Use six colon-separated hexadecimal octets. Wick rejects multicast, zero,
reserved bridge addresses and conflicting assignments. Static MACs require
a single replica. The guest sets addresses before bringing up each link.
The disposable VM test in `src/wick/harness/compose_bridges_test.py` checks
the addresses against both Engine inspection and the guest interfaces.

Wick renders both boolean values for `enable_ipv4`, `enable_ipv6`,
`internal` and `attachable`. Startup requires IPv4 enabled and IPv6
disabled. The legacy `external: {name: shared}` spelling resolves the
same pre-created bridge as `external: true` with `name: shared`.
Across networks, volumes, secrets and configs, `external: {}` also marks
the resource as external. The declaration key supplies the default name.
If both `name` and `external.name` are present, they must agree. Config
can display network names outside Wick’s supported bridge naming rules.
Launch still validates the selected network names.

### Attachable bridges

Use `attachable: true` to let standalone containers join a running
project by bridge name or ID. For example, with `-p demo` and an
attachable `data` network, run
`wick run --rm --network demo_data busybox:1.37 nslookup db`.
Each manual join selects one bridge and retains its internal restriction,
IPAM reservations and dynamic allocation range. Network inspection lists
the running endpoints on that bridge.

Standalone containers do not receive Compose service labels. They survive
`compose down --remove-orphans`. Native bridges are available for joins
while a created or running member reserves them. Removing the last member
releases the bridge. Choose the network at container creation. Connecting
or disconnecting existing containers remains unsupported. Set `attachable`
on a project bridge, not an external network.

### Internal bridges

Set `internal: true` on a project network to keep its traffic local. A
service attached only to internal bridges can reach other members and
resolve their names. It has no default route. Custom DNS servers must be locally reachable. Wick rejects published ports, `NET_ADMIN` and privileged exec for
these services. A service attached to a regular bridge as well gets its
default route through that bridge, even if the internal bridge has a
higher `gw_priority`. A dual-connected service can still proxy traffic.

```yaml
services:
  web: {image: nginx, networks: [public, data]}
  db: {image: redis, networks: [data]}
networks:
  public: {}
  data: {internal: true}
```

External networks cannot be marked internal. Remove existing containers
before changing the isolation of a shared bridge. Wick rejects conflicting
settings among active members.

### Service links

Use `links: [db:sql]` to resolve `sql` from the declaring service.
The short form `links: [db]` uses `db` as the lookup name. Both add a
required startup dependency with restart propagation unless an explicit
`depends_on` entry already exists. A service can also reference an
existing container on a shared bridge with
`external_links: [back-api-1:upstream]`. External links add no startup edge.

Config preserves link strings before checking guest DNS constraints.
Launch validates target and alias names and enforces the expansion limit.
Link names are private to the caller. They follow the current addresses
of running containers that share a bridge. Other services can still reach
the target using any public service or network names. Each container can
request up to 24 distinct target and alias pairs after replica expansion.
For example, `web-2` with `links: [db:sql]` in project `demo` can use
`sql`, `db-2` and `demo-db-2` to reach the database replicas. The suffix
comes from the caller. Compatibility mode uses underscores. Generated
aliases must fit the 63-byte DNS name limit. A one-off `run` also gets
private links to existing regular containers of its service by service,
short container and full container name. See Compose v5.8.1
`pkg/compose/service_containers.go`, `getLinks`.
Link aliases follow the network name rules below. Wick uses its managed resolver for
links even with custom `dns` servers. It does not
inject legacy Docker link environment variables.

### Network-scoped aliases

On a user-created bridge, Docker create and run accept repeatable
`--network-alias` and its hidden spelling `--net-alias`, including the
`container create` and `container run` routes. Aliases accompany a network
name or ID and may be combined with IPv4 assignment. Compose services
can declare `networks.<name>.aliases` independently on each bridge. A
caller must share a bridge where the alias is declared. If several match,
the resolver returns the first matching address in project bridge order.
`compose run --use-aliases` additionally advertises the service name and
configured aliases for the one-off container; by default it advertises
only its unique and container names. Explicit false restores the default.
The service identity remains unique even when DNS names are shared.

Set `networks.<name>.use_service_name_alias: false` to omit the automatic
service name. The container name must be a valid local DNS name. Explicit
aliases remain available, including on one-off runs with `--use-aliases`.
The setting applies independently on each bridge. For example, this
service answers to `front` on the public bridge and to both `app` and
`backend` on the private bridge.

```yaml
services:
  app:
    image: alpine
    networks:
      public: {aliases: [front], use_service_name_alias: false}
      private: {aliases: [backend]}
networks: {public: {}, private: {}}
```

Compose service names, container DNS names and aliases accept dotted
names and underscores, such as `api_worker` and `db.internal`. Names
are case-insensitive for lookup and limited to 63 bytes in total. Use
nonempty labels of ASCII letters, digits, underscores and interior hyphens.
The final label cannot be `localhost`. Wick checks exact names on shared
bridges before sending an unmatched qualified query upstream.

The private DNS resolver accepts up to eight explicit aliases per
container and returns matching active slot addresses, including
aliases shared with other containers. Inspect reports endpoint aliases.
The resolver retires aliases when slots stop and restores them on restart.
The built-in Docker network modes reject explicit aliases. Advanced
Docker network attachment syntax,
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
An empty list drops out of normalized output. A path of `-` reads a literal
file. Later files override earlier entries. Inline `labels` take precedence and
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

Containers inherit image `LABEL` entries. Service labels, including empty
strings, take precedence. The engine ignores image keys under
`com.docker.compose.*` and supplies verified project metadata separately.
The combined image and user labels must fit 128 entries and 4 KiB of
encoded JSON. Explicit labels require the pool's `container_labels`
capability. Inspect, container lists, label filters and container events
use the merged values. For example, run
`wick compose ps --format '{{.Label "org.opencontainers.image.version"}}'`.
See OCI Image Spec v1.1.1 `config.md` and Moby v28.5.1 `daemon/commit.go`,
`merge`. The [monitoring adapter](MONITORING.md) forwards only its
allowlisted service labels and project identity.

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
declaring file. This also applies to explicit `pre_start` hook binds,
environment files and label files, and to Watch paths in included or
extended services. Dockerfiles stay relative to their build context. Use
`!reset` or `!override` on a child field to discard inherited values.

The resolver caches up to 16 external files per invocation and bounds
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

Use `--all-resources config` to keep unused networks, volumes and secrets.
`--ansi auto|always|never` controls progress colors. The legacy `--no-ansi`
option disables them. `COMPOSE_ANSI` supplies a default from the environment
or project env file. Compose 5.8.1 gives that variable precedence over the
root `--ansi` flag. Use `auto` to avoid conflicts
between `never` and tty progress or `always` and plain progress.
`-v` and `--version` report Wick’s version offline.

Use `--project-directory DIR` or the legacy `--workdir DIR` before the
command to set the base for discovery, default project name, default
`.env` and relative paths inside the project. Explicit `-f` and
`--env-file` arguments stay relative to the calling directory.

Without explicit files Wick searches the selected directory and then each
parent up to the filesystem root. In the nearest matching directory it takes the first
of `compose.yaml`, `compose.yml`, `docker-compose.yml`, `docker-compose.yaml`.
It then loads the first available override from that directory in Docker Compose 5.8.1 order,
`compose.override.yml`, `compose.override.yaml`, `docker-compose.override.yml`,
`docker-compose.override.yaml`. Explicit `-f` or `--file` disables discovery.
Specify files in merge order. One may be `-` for stdin. File arguments
are relative to the invocation directory. Without explicit files,
`COMPOSE_FILE` selects paths separated by `:` or `COMPOSE_PATH_SEPARATOR`.
An empty path is an error. Unset `COMPOSE_FILE` to restore discovery.
When this changes the project directory, the second directory’s `.env`
fills missing values below the invocation environment. This also applies to
parent discovery unless an explicit project directory pins the base.

Wick interpolates each file before applying the
[Compose merge rules](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/13-merge.md).
Commands, entrypoints and health test arrays replace earlier values.
Environment entries, build arguments and dependencies merge by key.
Changing the logging driver replaces its options. A plain null for
`logging`, `logging.driver` or an individual service limit such as
`ulimits.nofile` fails validation. Use `!reset null` to clear the setting.
When a base file supplies a collection, an override can supply a single
entry such as `environment: MODE=debug` or `dns_opt: timeout:2`. This also
works for labels, annotations, sysctls, extra hosts, build arguments and
additional build contexts. Use lists or mappings in the base file.
When extending DNS, tmpfs, env_file or label_file lists with a mapping,
Compose sorts the new entries before appending them. A null value contributes
just the key, so `dns_opt: {rotate: null}` adds `rotate`. For key-value
overrides such as environment or labels, a list under one key expands into
sorted entries and the last value wins. Use a scalar for an explicit value.
A bare boolean or number replacing the entire collection contributes no
entries. For example, `labels: false` keeps existing labels, while
`labels: "false"` adds a label named `false`. Use `!reset` to clear a field.
A short dependency override such as `depends_on: [db]` restores
`service_started` and `required: true` while retaining an explicit restart
setting. Ordinary lists append distinct items in order. For example,
overlapping `group_add` entries appear once, and repeating a lifecycle
hook with reordered mapping keys does not run it twice. The order of
arguments in a hook command still matters. Use `!override` to replace
an entire list.
Service environment files retain the first position of each path and use
the last remaining specification for it. During file merges, Compose skips
entries identical to an earlier normalized descriptor, including its default
`required: true`. A later mount, service config or service secret
replaces the entry at the same target within its list, even in one file.
The last grant keeps the first position. Omitted targets match `/SOURCE`
for configs and `/run/secrets/SOURCE` for secrets. Explicit targets match
literally. Build secrets use separate BuildKit IDs. For service configs,
service secrets and build secrets, normal rendering drops `x-` metadata
and empty `uid`, `gid` and `target` strings. Raw rendering preserves them.
Short volume syntax
cleans repeated slashes, `.` and `..` before matching targets, even in a
single file. The last match keeps the first entry's position. Long syntax
matches literal targets first. Normalization then cleans those paths and
reports collisions. Use `--no-normalize` to retain long-form paths.
Duplicate short TCP port mappings collapse. Compose distinguishes
`published: 8000` from `published: "8000"` during merging, even though
both render as strings in normalized output. Use the same type across
files to replace a binding. Two requests for the same fixed host port
and protocol fail at launch. Overlay mapping values accept `!reset` to remove a field
and `!override` to replace a complete field, for example `ports: !reset []`.
Within a list, `!reset` omits that item and `!override` retains it.
Neither directive on a list item removes an inherited index. Use the field
tag to clear a whole list. Explicit `!!str` preserves scalar text.
Wick also accepts typed scalars (`!!int`, `!!float`, `!!bool`, `!!null`)
and matching collection tags (`!!seq`, `!!map`). Plain numbers and
booleans convert before interpolation. For example, an environment value
of `0012` becomes `10` by YAML octal rules. Quote it or use `!!str` to
pass all four digits. Wick supports signed 64-bit integers and finite
floating-point values. Other YAML tags are unsupported.

The field generator reads string-only properties from the pinned Compose
schema. Quote numeric and boolean values in these fields, including
`image: "123"`, `hostname: "true"` and `cpuset: "0"`. An alias retains
the type of its anchor. List items follow the schema too. Write
`command: [sleep, "30"]` and `healthcheck: {test: [CMD, "true"]}`.
Numeric entries remain valid in `group_add`, `expose` and `ports`.
Environment and label mappings accept numbers and booleans, while
their list forms require strings.

For boolean fields that accept strings, Wick recognizes `true`, `yes`,
`on`, `y` and their counterparts `false`, `no`, `off`, `n` after
interpolation, ignoring case. Prefer YAML booleans. Numeric `1` and `0`
are invalid. The `use_api_socket` grant requires an actual YAML boolean.
With `--no-interpolate`, `depends_on.required` also requires a boolean.
Combining `--no-interpolate` with `--no-normalize` preserves the declared
project name or omits it when absent, even with a `-p` override.
List dependencies default to `service_started`. Each long-form dependency
requires an explicit condition, even in raw config. Raw config preserves
`x-` metadata on health checks and dependencies. The startup planner
ignores that metadata when evaluating readiness.

Network aliases and link-local addresses
are deduplicated. An IPAM override selects the subnets to keep and inherits
settings such as the gateway only for matching subnets.

Service file reads, relative path resolution, profile selection and
planning use the merged project. The three-slot VM test checks stable IDs
after rewriting a local override, a missing env file before any mutation,
and replacement of only the edited service.

## External service providers

`wick compose config` accepts services managed by a provider, including
services without an image or build. For example, `provider: {type: example,
options: {region: west, replicas: 2}}` renders each option as a list of
strings. A provider receives no implicit default network. The image selector
omits services with neither an image nor a build.

Wick does not invoke host provider programs. Selecting a provider for startup,
including through a dependency, fails before container creation even if it
declares an image. An inactive profile can keep a provider out of local startup.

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

Quote service patterns so the shell leaves them intact. For example,
`wick compose config 'web[1-3]'` selects active matching services. The
Compose Go v2.17.0 `types/project.go` selection rules support `*`, `?`,
bracket ranges, negated classes such as `[^2]` and backslash escapes.
Wick expands patterns for config and its hash selector, alpha viz, build,
pull, push, up, create, plan, restart and start with a project file.
Every expanded pattern must match. Overlaps select
a service once. Patterns do not enable inactive profiles. Single-service
commands such as run still require an exact name.

Compose 5.8.1 validates service patterns against the project for stop,
kill, pause, unpause, rm, ps, logs and volumes, then filters Engine
records by literal service labels. For example, `stop 'web*' db` stops
only db even when web1 and web2 exist. Top and images also filter literally
and accept unmatched patterns. Use explicit names for these commands.

For `config SERVICE...`, the rendered model and `--images` include the
selected services and their dependencies. Compose checks the active project
before enabling profiles for disabled targets. If an active service requires
a disabled dependency, enable its profile with `--profile` even when naming
that dependency explicitly. The `--images` and `--profiles` selectors read
service environment files by default, including those of other active
services. The `--services`, `--volumes` and `--networks` lists describe the
active project before target filtering. If several list flags are enabled,
the order of precedence is services, volumes, networks, profiles and images.
Repeat a flag with `=false` to clear it. Boolean options accept Go
`strconv.ParseBool` spellings such as `1`, `0`, `True` and `False`.
Arguments after the service in `run` and `exec` pass through unchanged.

Naming a disabled service activates its profiles. Naming an already active
service leaves the enabled profiles unchanged. Compose checks required
dependencies before applying `--no-deps`, including for `run` and `up`.
Enable separate dependency profiles explicitly, or mark an optional edge
with `required: false`. Use `--no-deps` to omit dependency startup and
readiness waits. Targeted `--force-recreate` forces only named services.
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

`ps`, `start`, `stop`, `restart` and `down` operate on active services by default.
Targeted `down` includes active services that depend directly or transitively on
a target, even without `restart: true`. Dependents stop first. Unselected
containers retain their slots and port reservations. See Docker Compose 5.8.1
`internal/depgraph/depgraph.go` (`WithRootNodesAndDown`).
The project still goes through parsing, interpolation and command-specific
validation. Inactive services skip service environment file reads, secret
materialization, builds and pulls.

The three-slot stack test exercises a profiled tool, worker and database,
a linked build input and inactive peers with unavailable inputs. It verifies
container IDs across repeated startup, forced replacement and teardown.

## Legacy project names

Use `wick compose --compatibility` or set `COMPOSE_COMPATIBILITY=1` to
generate names such as `demo_web_1` and default build tags such as
`demo_web`. Explicit names and image references stay unchanged. Use the
same setting for subsequent invocations. Deploy remains unsupported.

## Service hooks

Use `pre_start` for up to 16 ordered init containers before service startup.

```yaml
services:
  api:
    image: example/api:dev
    pre_start:
      - command: ./migrate
      - command: ./check-config
        per_replica: true
```

Wick runs the first step once per bring-up and the second before each new
or resumed replica. A kept running replica skips initialization. Creating a
stopped container defers initialization until startup. Each step gets a
temporary container with a unique name. Wick waits for exit and removes
the container. A failed step stops the sequence and prevents dependent
services from starting. Use `plan --offline` to preview the steps.

The init container inherits container fields such as image, environment
and entrypoint. Override them in the step as needed. Explicit mounts take
precedence by destination. Compose v5.8.1 `pkg/compose/pre_start.go`
appends the parent last, so parent mounts take precedence over other
inherited mounts. Use `depends_on: [seed]` on the service with
`volumes_from: [seed:ro]` on the hook so the selected provider exists
before the hook runs. Wick resolves named volumes and binds from the
project and looks up anonymous volumes on the provider's first replica.
Use `volumes_from: [container:demo-seed-2:ro]` on the hook to inherit
storage from an existing replica in the same project.

An init container can join a running sibling with `pid: service:seed`,
`ipc: service:seed` or `network_mode: service:seed`. Select the sibling
with `depends_on` on the parent. Replica 1 of the sibling must be running in the
same project. IPC requires `ipc: shareable` on the sibling. A network
join uses the sibling's network instead of attaching inherited networks.
On bridge networks, runners use service and hook aliases and participate
in gateway selection using the hook’s network priorities.

Init containers need a free Engine slot and use the one-off container
restrictions. The one-off target of `compose run`
skips initialization. The Engine wait request times out after 300 seconds.
The disposable socket test in `src/wick/harness/compose_init_test.py`
checks ordering across replicas, failure and cleanup.

Use `post_start` and `pre_stop` for ordered, noninteractive commands in
each service replica. A hook can set `user`, `working_dir`, and
`environment`. Use an explicit shell for pipes or redirects. Wick rejects
privileged execution and validates up to 128 commands per phase before
applying the plan.

Creating a stopped service defers its hooks until start. Keeping an
already running container skips startup hooks. A failing pre-stop hook
blocks an explicit stop. Foreground shutdown still attempts to stop
containers after reporting hook errors. Automatic guest restarts and
rollback cleanup skip these hooks.

`compose run` executes the service's `post_start` hooks in order on the
one-off container. Attached runs process stdin and output while hooks run.
Detached runs wait for the hooks before printing the container ID. A hook
failure leaves an already started detached container running. Use `--name`
to make it easy to inspect or remove. Successful hook output stays out
of the one-off command's output. Failures report up to 2048 bytes from
the last ten lines, preferring stderr. Run
`python3 -B src/wick/harness/compose_run_hooks_test.py PATH_TO_WICK`
with a signed runtime to exercise both paths.

## Service lifecycle commands

`pause` and `unpause` operate on running service replicas. `ps --status
paused` shows suspended containers. `kill` sends SIGKILL by default.
Use `kill -s TERM web` to send a different supported signal. With no
service arguments, `--remove-orphans` also signals running containers outside
the active service list, including services in inactive profiles. Explicit
service arguments still restrict the targets. If no running container matches
a known service, kill reports `No container to kill` and succeeds. See Compose
5.8.1 `cmd/compose/kill.go` and `pkg/compose/kill.go`.
These commands act only on containers with verified Wick project identities.

`rm` excludes one-off containers. With `-s`, Wick stops selected service
replicas in reverse dependency order **before** prompting. Declining the
prompt leaves them stopped. Wick inspects each original ID again and skips
running or vanished containers. `-f` skips confirmation. `-v` removes unused
anonymous volumes attached to those containers. Project-managed named
volumes survive. See Compose v5.8.1 `pkg/compose/remove.go`.

`wait` registers concurrent waits even under `--parallel=1`. Up to eight
clients can wait on the same managed container, including a pre-start
waiter from `run`. With `run --rm`, the run client waits for removal
while `wait` clients receive the process exit status. Without service
arguments, wait includes the entire Wick project, including orphans and
one-offs. If no targets are running, it reports recorded exits and zero
for containers that have never started. The final observed exit code becomes
the command status. `--down-project` then stops and removes the full project,
including orphans. It takes a fresh Engine snapshot after all waits finish,
recovers the full project dependency graph and uses stored stop timeouts.
As in a fileless down, YAML hooks are unavailable during this cleanup.
See Compose v5.8.1 `pkg/compose/wait.go` and `pkg/compose/down.go`. Wait rejects
dry runs. Pause, unpause, kill and rm accept `--dry-run` to preview actions
without changing container state.

## Inspection and one-off commands

```sh
wick compose ls -a --filter name=demo
wick compose volumes -q api
wick compose port --protocol udp api 53
wick compose images --format json api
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

- `ls` groups containers by project. Use `-a` to include stopped containers.
  Repeat `--filter name=...` to select projects matching any expression.
  For example, `--filter 'name=^(api|worker)-[0-9]+$'` selects numbered
  API and worker projects. The ASCII matcher handles anchors, word boundaries,
  groups, alternatives, character ranges, common classes, case folding and
  repetition. It skips unsupported expressions such as Unicode properties,
  patterns over 4096 bytes and groups nested more than 16 levels deep.
  Table and JSON reports use the container's `com.docker.compose.project.config_files`
  label. New containers record the ordered absolute paths of the primary
  file and overrides, separated by commas, with `-` for stdin. The
  `com.docker.compose.project.working_dir` label records the project directory.
  Both labels are visible to Engine clients and grant no filesystem access.
  Source metadata is limited to 4 KiB of encoded JSON without control
  characters. A path change alone does not replace existing containers.
  Older containers without this label show a blank file list.
- `volumes` lists volumes carrying the project label. Service arguments restrict
  the list to mounts on running containers. This includes read-only queries
  of externally labeled containers. Wick skips containers that disappear
  between listing and inspection. With `-p` alone, names match container
  labels. With `-p` and `-f` or `COMPOSE_FILE`, the named file must load and
  declare the requested services. Both `volumes` and `stats` can use
  `COMPOSE_PROJECT_NAME` without a Compose file. Existing unlabeled volumes
  stay unlabeled. Use `-q`, JSON or field templates such as `{{.Name}}`.
- `alpha viz` renders a Graphviz DOT graph without starting the engine.
  Select services and add `--image`, `--networks` and `--ports` for details.
  Indentation is bounded to 64 spaces or tabs.
- `alpha generate CONTAINER...` writes a starting point in YAML or JSON.
  Select exact names or unique ID prefixes. The output includes the selected
  containers' environment values and logging options, which may contain
  credentials. Review it
  before sharing. Named volumes are external. `--project-dir` makes bind
  paths relative. Generation retains explicit Compose container names and
  hostnames. It treats a hostname matching the short container ID as automatic
  so identical replicas can combine into a scaled service.
  Anonymous mounts get fresh volumes. Generation preserves volume and image
  subpaths and volume copy settings, but never copies stored data.
  It retains user labels, health checks, network aliases, internal networks,
  exposed ports, DNS, logging, shutdown and restart settings, tmpfs mounts,
  CPU, memory and process limits, ulimits and umask. It also keeps
  annotations, supplementary groups, dropped capabilities, security
  options and sysctls. Review access settings before launch. Generation
  omits added capabilities, automatic replica names and Compose and Docker
  Desktop metadata. Bind mounts under `/run/secrets/` become file-backed
  secret references. Review those paths, network names, restart policies
  and resource limits before starting the project. Generation recovers
  `depends_on` conditions and restart propagation between selected native
  services with dependency labels, including later replicas. Unselected
  services, external labels and one-offs supply no edges. New native
  containers also preserve `required: false`. Recovery from a Compose
  label alone defaults to required. The original build and unlabeled
  dependencies cannot be recovered. Network, PID and IPC joins
  use service references when the selected peer is the first replica or a
  standalone container. Other joins keep their container IDs and require
  those containers to remain available.
  Native network labels let generation recover logical keys, user labels
  and custom Engine names. Default names follow the new project name.
  Older records use the observed bridge name as the key. Generation
  preserves internal and attachable flags, gateway priority, explicit interface
  names and MACs, link-local addresses and service alias suppression.
  Generation reconstructs the subnet, gateway and dynamic range on custom
  IPv4 bridges. It keeps requested static addresses even for stopped
  containers and leaves dynamic leases unassigned. Engines advertising
  `auxiliary_addresses` also retain named IPAM reservations. Their encoded
  maps share a 16 KiB budget per container. Older containers lack these names.
  Network inspection exposes the range and reservations under `IPAM.Config`
  as `IPRange` and `AuxiliaryAddresses`.
- `events` streams container events for selected services. It uses UTC,
  supports `--json`, and replays the Engine's bounded history with `--since`.
  Use `--until` to end a replay or set a live deadline. Without service
  arguments, replay includes removed services. One-off runs are excluded.
- `stats` polls a fresh snapshot each cycle. Use `--no-stream` for one pass,
  `--aggregate` for project totals, `--all-projects` to include other projects,
  or `--all` for stopped containers. Project reports take table or JSON
  output and no service arguments. Omit `-p` with `--all-projects`. Rows sort
  by project and container name. Stopped containers and unavailable samples
  contribute to project counts with zero usage. Memory excludes inactive
  file cache when reported. Network and block I/O sum Engine counters
  before formatting. Wick counts non-loopback traffic once per private
  network namespace and disk bytes when the guest exposes cgroup I/O.
  Missing counters display as zero. Single-project container reports also
  accept custom templates and at most one service argument.
- Templates for `ps`, `stats` and `volumes` accept field paths, pipes,
  parentheses, `json`, `len`, `index`, ASCII `upper`, `lower` and `title`,
  `pad`, `truncate`, `split` and string-list `join`. Use `if`, `with`,
  array `range`, `else`, `end`, `eq` and `ne` for conditional output.
  For example, `ps --format '{{range .Publishers}}{{$.Service}} {{.PublishedPort}}{{else}}unpublished{{end}}'`.
  Container and volume rows expose labels by key with
  `{{.Label "com.docker.compose.project"}}`. These templates are bounded
  to 4 KiB and 512 expanded actions and blocks per row. They implement a
  subset of Go templates.
- `top [SERVICE...]` reports the running processes for each selected replica.
  It reads the guest cgroup and procfs directly, including during dry runs.
  The image does not need `ps`. Columns include the effective UID, guest PID
  and parent PID, process state, CPU time and up to 512 bytes of command
  arguments. Arguments can contain sensitive information. Wick requires a
  volume-enabled service pool and supports up to 256 processes per replica
  and 4096 rows per report. The Engine endpoint supports default columns.
- `commit --index 2 web demo/web:snapshot` saves a running service
  replica as a local ARM64 image. A volume-enabled pool is required.
  The guest freezes the replica during capture by default. Use
  `--pause=false` for a live snapshot that can race with writes.
  Wick flattens the root to one layer with the same limits and mount
  exclusions as `export`. Without a repository the local tag is
  `wick-commit:<config digest hex>`. Use `-a` for author and `-m` for
  a message. Repeat `-c` to set CMD, ENTRYPOINT, absolute WORKDIR,
  USER, STOPSIGNAL, HEALTHCHECK NONE, or a single literal ENV or LABEL
  assignment per instruction. Review the image before sharing it.
  Files in the writable layer, labels and regular environment variables
  may contain sensitive data. Injected guest secrets are excluded.
- `export --index 2 -o web.tar web` writes a managed replica's root
  filesystem to a new tar file. Omit `-o` for stdout. Select a replica
  when multiple containers match. Running and retained stopped roots
  are available on a volume-enabled pool. The archive excludes submounts
  such as host binds, volumes, configs, secrets and procfs. It includes
  files beneath those mounts from the underlying image. Symbolic links
  are archived without following them. The transfer window is 16 MiB
  including framing, with at most 4096 entries and 32 directory levels.
  Special files and oversized trees fail the export.
- `cp` copies a local file or directory to all matching managed replicas.
  Use `--index` to select one or `--all` to include one-off containers.
  Reads use the first matching container. Select a single destination for
  stdin archives. Wick's archive limits and link checks apply to both directions.
- `port` shows observed bindings for a running service. Supply a private port
  to print the host endpoint, optionally selecting `--index` or `--protocol`.
- `images` resolves container manifests against the local image catalog.
  Quiet mode deduplicates full image IDs. Table sizes use bytes and creation
  times use UTC. Configured tags may have moved since container creation.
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
  for file-based projects. Without a default file, `-p` or
  `COMPOSE_PROJECT_NAME` selects existing containers for inspection and
  lifecycle commands. External Compose labels can supply read-only listings.
  Mutations require Wick ownership. Fileless stop and restart use the container's
  stored grace period unless given an explicit timeout. Fileless start, stop,
  restart and down recover dependency order, conditions and restart propagation
  from the lowest numbered native replica's `com.docker.compose.depends_on` label.
  Missing services and one-offs supply no edges. Compose 5.8.1 omits the
  optional flag from that label. When the Engine advertises
  `optional_dependencies`, Wick records `required: false` separately at
  creation. Fileless startup can then continue after an optional dependency
  fails its health check. Older records with only a label default to required.
  Fileless `down` ignores targets already gone. If none of the requested
  services remain, it skips all cleanup, including `--remove-orphans`.
  Hooks, launch, build and config still require YAML. Missing explicit
  paths fail before any container action.
  Repeated `--filter` uses the last value. Other filter keys are unsupported.
  States include created, running, paused, exited and restarting. Results
  sort by container name. Quiet and service listings need one snapshot.
  Table and JSON listings join Engine container summaries by full ID and
  omit containers removed or changed to another state between requests.
  The table shows name, image, quoted command, service, age, status and
  published ports. JSON adds project, health, exit code, creation time,
  publishers, labels, mounts and networks. Older servers without the
  container list capability return only snapshot information.
  Use `--no-trunc` for full IDs, commands and mount names. Quiet output
  always prints full IDs. Command truncation counts Unicode code points,
  so wide characters may differ from Compose 5.8.1. Formats include
  `json`, `raw`, `table` and field templates such as
  `--format 'table {{.Service}}\t{{.Status}}'`. A template referencing
  `.Size` requests the writable and virtual sizes on managed overlay
  roots. Ordinary listings skip that scan and show `0B` when size data
  is absent. The socket regression is
  `python3 -B src/wick/harness/compose_ps_dry_run_test.py PATH_TO_WICK`.
  The disposable runtime regression is
  `python3 -B src/wick/harness/compose_ps_filter_test.py PATH_TO_WICK`.
  Orphan listing and removal share the disposable runtime regression
  `python3 -B src/wick/harness/compose_orphans_test.py PATH_TO_WICK`.
- `logs` reads retained output and `-f` follows the selected containers
  concurrently. `--dry-run` before or after `logs` still reads the Engine
  and streams output, as in Docker Compose v5.8.1. Explicit `--dry-run=false`
  also reads logs. A positive `--index` selects one replica and requires
  exactly one service argument. Zero and negative values disable that filter.
  `--since TIME` includes lines at or after a shared cutoff.
  `--until TIME` excludes lines at or after its cutoff and ends live following
  when that time arrives. Both filters can be combined.
  Use a duration such as `42m`, `1h30m` or `.5ms1µs`, nonnegative Unix seconds, or an ISO date
  with optional time. Logs and events use the local time zone unless you
  specify `Z` or a numeric offset such as `+05:30`. Timestamps accept up to
  nine fractional digits.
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
  Docker run. TTY output is merged. For one-off runs, CLI terminal settings
  override the service YAML `tty` field.
- `run` creates a one-off container on the service network with
  a generated DNS alias. Attached runs return the process exit status.
  They retain the container and its logs by default. Use `--rm` to remove
  it on exit or `compose rm -f SERVICE` to remove stopped instances later.
  The container inherits the service environment, mounts, secrets and
  entrypoint. Arguments replace the command. Use `-u USER[:GROUP]`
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
  directory. Attached runs retain anonymous storage unless you use `--rm`.
  Use `compose rm -v` to remove it with a stopped container. Short syntax supports `ro` and `rw`;
  existing bind grants and the eight-mount limit apply, including up to eight CLI flags.
  Engine names reserved for generated
  anonymous volumes are rejected. Run `python3 -B
  src/wick/harness/compose_run_volume_test.py zig-out/bin/wick` to exercise
  the override and cleanup paths.
  SIGINT and SIGTERM target the started container by full ID. Retained
  runs forward the signal and leave the container available for inspection.
  Attached `--rm` runs request forced removal on interruption.
- `run --detach` (or `-d`) returns the full container ID after startup.
  Without `--rm`, the job and its logs remain available through Docker
  inspect, logs, wait and rm. `--rm` removes the container on exit.
  Detached auto-removal leaves generated anonymous volumes for volume prune.
  One-off containers use Wick’s generated service alias and are excluded
  from ordinary service reconciliation. Remove retained jobs explicitly by
  ID or with orphan cleanup. Up and run preserve active jobs.
  Both modes omit the service restart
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

Compose accepts up to four private paths across both forms. For example,
`tmpfs: ["/tmp:size=4m", "/run:mode=0755", "/scratch/cache"]` gives the
last two paths 6 MiB each. Explicit sizes come out of a shared 16 MiB
budget. Unspecified sizes split the remaining whole pages equally.
Mounts divide 4,096 inodes equally and default to mode `01777`.

Use `tmpfs: "/tmp:size=4m,mode=0700"` or long-form `type: tmpfs` with
`target: /tmp` and `tmpfs: {size: 4m, mode: 0700}`. Wick accepts modes up
to `01777`. For a non-root service, use
`tmpfs: "/cache:uid=1000,gid=1000,mode=0700"`. Add `ro` to the option list
or set `read_only: true` alongside `target` on a long-form mount to block writes.
A later `/cache:size=4m` replaces an earlier `/cache:size=1m` in place.
Compose matches short entries by the text before the first `=`. Different
option orders can still produce overlapping mounts, which Wick rejects.
Wick always applies `nodev,nosuid,noexec`. Config can display sizes above the
guest budget, but launch rejects them. Paths must be absolute,
at most 128 bytes and 16 components deep. Wick rejects symlinks, overlapping
mounts, system paths under `/dev`, `/sys`, `/proc` or `/etc`, and reserved
secret and socket paths. A private `/run` cannot hide secrets or the Docker
socket. Use `shm_size` to reduce the default 64 MiB
private shared memory mount. Zero selects the default for services
and builds. Config can render sizes outside the guest's launch limits.
Service sizes can be any positive byte count up to 64 MiB. IPC peers
use the provider's allocation.

On overlay guests, `storage_opt: {size: 32m}` caps the writable image layer
with a private memory-backed filesystem. Image layers, volumes, private scratch mounts and
`/dev/shm` are outside this cap. The writable layer survives a container
restart through the retained root mount. Removing the container releases
it. Use a named volume for persistent data. Disk usage inspection is
unavailable for these memory-backed layers. The writable layer accepts
positive byte counts through 64 MiB. Inspect retains the requested byte
counts. The guest rounds each mount up to a 4 KiB page before allocation.
For example, a 4,097-byte scratch mount consumes 8 KiB of the shared
16 MiB scratch budget. The guest's remaining per-slot budget still applies.

Short mount options apply from left to right in service volumes and
`run -v`. The last `ro` or `rw` wins, as does the last propagation mode.
Config renders all six Linux propagation modes. Launch accepts `private`
and `rprivate` and rejects shared and slave propagation. Use `:z` or `:Z`
in short form, or `bind.selinux` in long form. Wick preserves these options
in config output. macOS has no SELinux labels to change. The guest sees a
single private filesystem for each share, so `bind.recursive` values
`enabled`, `disabled`, `writable` and `readonly` have no nested guest mounts
to affect. Use `read_only: true` or `:ro` to protect the bind itself.
Consistency hints have no effect on the shared filesystem. Named volumes accept `:nocopy` as
shorthand for `volume.nocopy: true`.

Use `volume: {subpath: app/logs, nocopy: true}` with a named or external
volume to mount an existing directory within it. Create the directory before
starting the consumer. Wick resolves up to 16 relative components and 256
bytes beneath the volume root. Missing directories, symlinks, nested mounts,
absolute paths and traversal fail the launch. Read-only protection and
copy-up apply to the selected directory.

## Sharing service mounts

Use `volumes_from` to share a service's declared binds and volumes.
For example, starting `backup` here also selects `db`.
Volume inheritance alone does not propagate a restart. When the same
service also supplies a PID, IPC or network namespace, restarting the
provider restarts the consumer too. An explicit `depends_on` entry takes
precedence. Use `restart --no-deps` to restart only the named service.

```yaml
services:
  db:
    image: alpine
    volumes: [data:/data, /cache]
  backup:
    image: alpine
    volumes_from: [db:ro]
volumes:
  data: {}
```

Config uses the service name before the first colon for dependency
discovery and retains the full reference. Launch accepts only the default,
`:rw` and `:ro`. The default and `:rw` preserve each source mount's permissions.
`:ro` makes every inherited target read-only. A local mount takes
precedence at its target. When providers overlap, the last provider
in `volumes_from` wins, including mixed service and container references.
See Moby v28.5.1 `daemon/volumes.go`, `registerMountPoints`, steps 2–3.
Wick retains explicit `:ro` even where Compose v5.8.1 drops the suffix
while resolving references. Sharing works across service chains. Wick
resolves named volumes and binds from the selected project, so apply
source configuration changes together with the consumers.

For an anonymous volume, every consumer shares the first provider
replica's volume. Other replicas keep separate storage. Scaling up leaves
existing consumers in place when replica 1 is retained. A per-replica
`pre_start` hook inherits its parent replica's storage. Explicit sibling
references in the hook still select replica 1. Wick reuses the generated
volume name from the create plan or the retained container's mounts.
See Compose v5.8.1 `pkg/compose/service_containers.go` and
`pkg/compose/containers.go`. A missing destination fails before container changes. Providers
can also have private tmpfs mounts, secrets and configs. Those grants stay
with the provider, including file configs mounted as binds. The same
restriction applies to explicit init hook providers. `config` preserves
`container:NAME[:ro|rw]` without adding a service dependency. Use an existing managed container in the same project to select
a specific replica, for example `volumes_from: [container:demo-db-2:ro]`.
Names, 12-character IDs and full IDs resolve to the full container ID
before creation. The provider may be stopped. One-off and foreign
containers are excluded. Named and anonymous volumes retain subpaths.
Shared project binds retain their permissions. Image, guest monitoring
and control socket mounts stay private. A service reference requires a selected provider
with at least one replica.

Run `python3 -B src/wick/harness/compose_external_volume_test.py PATH_TO_WICK`
for socket checks. Append a disposable Engine socket path with Alpine
3.22 cached to check replica isolation and read-only sharing live.

## Service mounts

Combine live source, a nested dependency volume and a separate config file
with the [Compose service volumes syntax](https://github.com/compose-spec/compose-spec/blob/2109aa20513b6aa60c40c994b7b1496911734187/05-services.md#volumes).
Managed Wick accepts Mac paths under your home directory, `/Volumes`
and `/private/tmp`. Wick resolves `/tmp` to `/private/tmp`. Several
projects can mount unrelated directories concurrently. A source may be
outside the Compose directory. The same policy applies to Docker API
clients. A multi-bridge project reserves the network pool until its
containers are removed.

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

Networks, configs, secrets and volumes accept `labels` as a mapping or a
list of `key=value` strings. A bare key gets an empty value. On Engines
advertising `network_labels`, native bridges expose user labels to network
inspection and list filters. Compose adds its project, network key and
version labels. Together they can use up to 128 entries and 4 KiB of JSON
per bridge. Shared external bridges keep their existing labels. Config and
secret labels stay in the model since local grants do not create Swarm objects.

Use `volume: {labels: {tier: cache}}` on a long-form anonymous volume to
store labels alongside its cleanup marker. With a named source, set labels
on the top-level volume instead. Existing volumes retain their initial labels.

Offline `config` and `config --volumes` accept volume plugins and local
driver settings such as NFS. They contact no storage drivers. String and
numeric options render as strings in the typed model. Only a string
`device` with explicit `driver: local` and `o: bind` resolves as a host
path. This also applies with `--no-interpolate`. Use `--no-path-resolution`
to preserve the original path.

Launch and `down -v` require local storage. Top-level volumes accept
`driver: local`, `labels` and an explicit `name`.
Volume labels are applied on creation and share a 2 KiB encoded limit with
the project and volume keys. Changing them leaves existing data in place. Use
`external: true` for an existing volume managed outside the project.
Without a name, the external volume uses its declaration key. The legacy
`external: {name: shared}` spelling also works. Wick checks availability
before startup and again when mounting. `down -v` skips external volumes.
Do not declare the same engine name as both external and project-managed.

To share an existing directory under a volume key, use the local bind driver.

```yaml
services:
  web:
    image: nginx
    volumes: [assets:/usr/share/nginx/html:ro]
volumes:
  assets:
    driver: local
    driver_opts:
      type: none
      o: bind
      device: ./public
```

Compose keeps the key in config output. At launch Wick uses a bind mount
under the usual host sharing rules. The directory must exist. With
`driver: local` and `o: bind`, relative devices resolve from the Compose
project directory. Use an absolute device for `o: "bind,ro"` or
`o: "bind,rw"`. Read-only access on either the declaration or the service
wins. The same rules apply to `volumes_from` and `run -v`. Wick creates no
Engine volume for these aliases, so they have no Engine volume labels or
image data copy and `down -v` leaves their files in place. Other local
driver options and guest resource paths are rejected.

Use an image mount to read a directory from another image.

```yaml
services:
  app:
    image: alpine
    volumes:
      - type: image
        source: busybox:1.37
        target: /tools
        image: {subpath: bin}
```

Omit `image.subpath` for the whole image. Wick mounts a read-only,
non-executable directory with device nodes and set-ID bits disabled. A
subpath must be a relative directory without symlinks or traversal.
These mounts require a managed overlay pool with image preparation
support and a free preparation slot. Each distinct mounted image uses
a base slot until all its containers are removed. Wick pulls missing
images during startup unless pulls are disabled. A changed local digest
participates in recreation. The guest checks the extracted manifest before
attaching it. No Docker volume is created or deleted.

For an anonymous volume, use `- /app/node_modules` or omit `source` from
the long volume entry above. No top-level declaration is required.
In a volume-enabled managed pool, Compose also reads the image's
`Config.Volumes` after pulls and builds. A Dockerfile `VOLUME` creates
anonymous storage unless the service already mounts that destination.
Image defaults count toward the eight-mount limit. Offline plans omit
image defaults. See OCI Image Spec v1.1.1 `config.md` and Compose v5.8.1
`pkg/compose/create.go`, `buildContainerMountOptions`.

Each replica gets separate storage. Compose reuses it by target when
recreating a container. Use `wick compose up -d --force-recreate -V`
(`--renew-anon-volumes`) to start with fresh volumes. Plain `down` leaves
the volumes on disk. A subsequent `up` creates new ones. Use a named
volume for data that needs to survive this cycle. A one-off `run --rm`
cleans up its anonymous volumes on exit.

Use `down -v` or `down --volumes` to remove named volumes referenced by
selected services. Wick checks the volume's `com.docker.compose.project`
label before deletion. It skips missing, unlabeled and foreign volumes.
Targeted teardown preserves names used by services outside the selection,
including inactive profiles and aliases that resolve to the same volume.
The Engine removes anonymous volumes with the service container using
persisted labels. Orphan cleanup leaves those volumes in place.
Preview candidates with `down --dry-run -v`. The engine retains volumes still
in use. Bind mounts and detached anonymous volumes from earlier runs are
left alone. After plain `down`, a later `down -v` can still resolve named
volumes from the Compose file. The deprecated `--volume` spelling also works.

Without a Compose file, `compose -p NAME down -v` discovers named volumes
through both project and volume labels. A targeted fileless teardown only
considers named volumes mounted by the selected containers. A later
project-wide teardown can find labeled volumes even after containers are gone.
Fileless `--rmi all` uses image references recorded on regular containers.
Wick skips absent references instead of guessing tags. See Compose 5.8.1
`pkg/compose/compose.go` (actualVolumes) and
`internal/projectloader/generate.go` (ServiceOfContainer).

Use `down --rmi local` to remove implicitly named build images and
images labeled for the selected project and services, including explicitly
tagged builds. Use `down --rmi all` to also remove explicit service image
references without matching labels. The
selected services and enabled profiles determine the image names. Cleanup
runs after container removal, including when no project containers remain.
Combine with `-v`, or preview with `--dry-run`. Image references are
normalized and deduplicated. Missing images are tolerated and images
reported in use by the engine are retained.

Following [Compose v5.8.1 internal/images/prune.go](https://github.com/docker/compose/blob/v5.8.1/internal/images/prune.go),
label discovery takes the first tag of each matching image. These labels
can also come from imported images. Wick checks the config digest again
before deleting a tag discovered solely by label. A reassigned tag is kept.
Both modes also reclaim dangling image manifests and unshared content for
the same selection. `--remove-orphans` includes formerly declared services
while preserving disabled profiles and services outside a targeted teardown.
Dry runs show tag operations and skip the dangling content scan.
Older engines without project image support use only service references.

Run `python3 -B src/wick/harness/compose_rmi_test.py PATH_TO_WICK` for the
disposable socket regression and `python3 -B src/wick/harness/compose_rmi_live_test.py
PATH_TO_WICK` with a signed runtime for image retention and removal.

Run `python3 src/wick/compose/anonymous_test.py` with a built client and
an installed Wick engine to exercise this lifecycle in a temporary home.

Offline config can describe more mounts than the guest can start. Launch
accepts up to eight mounts per container, including multiple views of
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

Offline `config` accepts IPv4 and IPv6 host addresses, including short
forms such as `"[::1]:8080:80"` and `"2001:db8::1:8080:80"`. It preserves
SCTP declarations and long-form protocol and mode strings. Local launch
and `run --publish` require TCP or UDP on loopback or wildcard IPv4.
Unsupported addresses fail before publication. Long-form targets accept
decimal strings such as `"0080"`. Offline configuration reads unsigned
32-bit targets and omits zero targets from normalized output. Local
launch requires a target from 1 through 65535.

The default protocol is TCP. Wick maps an omitted host address to `0.0.0.0`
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
Use a bare target such as `80`, a zero host port such as `0:80`, or omit
`published` in long form to request a free port at start. Use
`127.0.0.1::80` to keep a dynamic mapping on loopback. A host range such
as `127.0.0.1:9000-9010:80` requests one available port, probing up to
1,024 candidates from the low end. Within a container, Wick reserves
fixed mappings first, then chooses ports for ranges in order of their
last candidate, then requests automatic ports. For example,
`9000-9002:80`, `9000-9001:81` and `9001:82` can coexist when all three
ports are free. Inspection keeps the requested mappings. Equal-length ranges such as
`9000-9002:80-82` expand into three fixed mappings. Each range sorts by the target port’s
decimal text, so `98-101` renders as 100, 101, 98, 99. Each target keeps
its corresponding host port. Short syntax accepts a leading plus sign and
zero padding. Host port zero requests an automatic assignment. Config
can display a host range starting at zero for a single target, but Wick
requires a nonzero lower bound when selecting from a range at launch.
Config expansion is
bounded to 4,096 entries per service. Inspect preserves the request in
`HostConfig.PortBindings` and reports assigned endpoints in
`NetworkSettings.Ports`. Restart can change the assigned port.

To publish both protocols on one number use
`ports: ["5000:5000/tcp", "5000:5000/udp"]`. `wick compose ps`, `docker ps`, `docker port` and inspect
report active bindings. Rebuild the Wick client and engine together.

For a one-off run, `wick compose run --rm -p 127.0.0.1:8089:80 web`
replaces the service's declared mappings with the requested binding.
Repeat the flag for multiple fixed or dynamic TCP or UDP mappings. Use `-P` to retain
the service mappings instead. The two options are mutually exclusive.
Other services keep their configured bindings, and the temporary listeners
are released when the one-off container exits.

Planning detects duplicate assignments and accounts for retained services
outside the file. Before applying a plan, `up` probes new host ports on
the Mac. For new containers with published ranges, the client sends the
selected candidates across services and replicas to engines advertising
`port_hints`. For containers staged with `create` or `up --no-start`,
port selection waits until startup. When starting staged or stopped
containers, Wick uses the Engine's stored mappings even if the project
file changed. Engines advertising `start_port_hints` accept fresh choices
for that start attempt. These preferences leave the original ranges and
service hashes intact. A different process can acquire a port between preflight
and start. In that case Wick tries the remaining candidates in range.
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

Set per-process limits using `ulimits` and an initial file creation mask
using `umask`. These settings apply to service processes, one-off runs
and exec commands. A scalar sets both limits. Use a mapping for distinct
soft and hard limits. Use YAML integers for build limits. Service limits also
accept quoted decimal integers. Config preserves limits outside the guest
range for inspection. Launch validates names, ordering and guest ceilings.

```yaml
services:
  app:
    image: alpine
    umask: "0027"
    ulimits:
      core: 0
      nofile: {soft: 4096, hard: 8192}
```

A leading zero selects octal. An explicit zero clears the mask.
Supported limits follow docker/go-units v0.5.0 `ulimit.go`. They include
`core`, `cpu`, `data`, `fsize`, `locks`, `memlock`, `msgqueue`, `nice`,
`nofile`, `nproc`, `rss`, `rtprio`, `rttime`, `sigpending` and `stack`.
The file descriptor ceiling is 1,048,576. Both `nice` and `rtprio`
require zero. Linux reports `locks` and `rss` in `/proc/self/limits`
but does not enforce them on the guest kernel. Use `mem_limit` for
a memory ceiling. The disposable VM test in
`src/wick/harness/compose_ulimits_test.py` checks the process limits
for services, exec, health checks and one-off runs.
The guest applies overrides after dropping privileges. A hard limit
above the inherited ceiling fails startup, including an unlimited
request (`-1`) where Linux imposes a finite ceiling. Use `pids_limit`
for a container-wide process count. Linux applies `nproc` per user.

Native Compose rejects `deploy`, including replicas, endpoint modes and resource limits.
Use service-level `mem_limit`, `cpus` and `pids_limit` for per-container
limits, including one-off runs. For example, `mem_limit: 1.5G` sets a
ceiling of 1,610,612,736 bytes. Service memory limits, reservations, swap,
service and build `shm_size`, and long-form `tmpfs.size` accept scientific
notation such as `1.5e1MiB` (15 MiB). Fractions of larger units round down
to whole bytes. A count in bytes must be integral.

`cpus` accepts scientific notation such
as `1.25e-1`. For startup, a nonzero count must fit the single-vCPU guest
and provide at least 1,000 microseconds per default period. Compose uses 32-bit
floating-point CPU counts. For example, `cpus: "0.333333333"` produces
`0.33333334` in config and 333,333,344 NanoCPUs in inspection. The guest
quota truncates to 33,333 microseconds per 100,000 microseconds.
Alternatively, use `cpu_quota` and `cpu_period` together or independently.
Both use microseconds. A period ranges from 1,000 through 1,000,000 and
defaults to 100,000. An explicit quota may exceed the period, up to the
Linux 6.12.121 CFS maximum of 2^44 − 1 microseconds. This does not
increase the guest's one-vCPU capacity. The minimum positive quota is
1,000 microseconds. Use `-1` for unlimited. Zero omits either setting.
For example, `cpu_quota: 12500` with `cpu_period: 50000` grants 12.5 ms
every 50 ms. Wick preserves these intervals in Engine inspection and the
guest cgroup's `cpu.max`. Leave `cpus` unset in this form.
`cpu_rt_period` and `cpu_rt_runtime` take integer microseconds in
`config`. Zero leaves scheduling unchanged. Startup rejects nonzero values
because the guest cgroup v2 controller cannot enforce real-time budgets.
Wick rejects integers outside the signed 64-bit range even when unquoted.
Compose 5.8.1 can wrap an oversized YAML integer to a negative value.
Available memory still depends on VM capacity. See the
[controller ranges](DETACHED.md) for Wick's CPU and process limits.
Use `cpuset: "0"` to pin the workload to the guest's single CPU.
Config preserves CPU lists and ranges for other machines. At launch
Wick accepts up to 128 bytes selecting only CPU 0, including `"0-0"`
and `"0-0,0"`. Inspection preserves the requested spelling. Unavailable
CPUs and malformed lists fail before container replacement.
Set `oom_score_adj` from -1000 through 1000. Positive values make the
workload more likely to be killed under memory pressure. Negative values
protect it. At -1000 the guest OOM killer skips the process, which can
shift pressure to other services. Exec sessions and health checks use
the same score. Wick preserves `oom_kill_disable: true` in config and
rejects it at launch because the guest uses cgroup v2.

Set `memswap_limit` to the combined RAM and swap ceiling. A positive
ceiling requires `mem_limit` and must be at least that large. Equal values
prohibit swap. Use `-1` for no swap ceiling or zero for the default.
The guest has no swap device, so increasing this ceiling adds no capacity.
Config accepts `mem_swappiness` from 0 through 100. Only zero is accepted
at launch because cgroup v2 lacks the per-cgroup swappiness control.

Use `mem_reservation` for best-effort memory protection under pressure.
Set at least 6 MiB and at most `mem_limit` when a ceiling is present.
Compose truncates fractional YAML numbers toward zero for `cpu_shares`,
`cpu_period`, `cpu_quota`, `cpu_rt_period`, `cpu_rt_runtime` and `pids_limit`.
Quoted values still require integers. Raw config preserves the fractions.
Launch checks the resulting integer limits against guest capabilities.

Use `cpu_shares` from 2 through 262144 to weight competing services.
1024 shares maps to the default CPU weight of 100. Both fields work
independently of hard limits. Zero leaves the corresponding default.

Paths beginning with `~/` resolve against the invoking process's `HOME`.
This applies to binds, environment and label files, config and secret files,
build contexts, SSH sources and Watch paths, including inherited service
and init hook settings. Bind sources must already exist. With
`config --no-path-resolution`, home paths keep their original spelling.
The `include` and `extends.file` references themselves use project-relative
or absolute filenames.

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
unmanaged containers and services omitted from the file. Scaled services can publish ephemeral ports or a range with room for
each replica. A shared fixed host port is rejected. Use
`wick compose port --index 2 web 80` to find the second replica's endpoint. Live binds can span replicas. Synchronized workspaces remain limited to one instance.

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

Wick merges the declared targets from both fields into
`Config.ExposedPorts` at creation. It deduplicates overlapping ranges
per protocol and includes ports inherited from image `EXPOSE` metadata.
The combined limit is 128 distinct TCP and UDP targets at launch. Running containers report private
targets as null bindings in `NetworkSettings.Ports`. Compose `ps` groups
consecutive private ports, and its JSON publishers use an empty URL and
published port zero. These declarations never allocate a host listener.
See Compose v5.8.1 `pkg/compose/create.go`, `buildContainerPorts`.

The [deploy rejection test](../src/wick/compose/vip_test.py) checks that
`config` and `up` reject deployment settings before contacting the engine.

## Job dependencies and shutdown

Short dependencies and `service_started` wait for the Engine start response.
Use `service_completed_successfully` for one-shot jobs. Wick waits once per
job ID before the first dependent, using Engine v1.52 ContainerWait with a
300-second receive timeout. A failed wait or nonzero exit aborts startup and
rolls back containers created during this invocation. Successful jobs remain
available for logs. The next `up` runs exited jobs again.
Long syntax defaults to `required: true` and `restart: false`. An optional
dependency can be disabled by a profile. Compose skips dependency
checks for services scaled to zero, including required services. When all
consumers mark a condition optional, a failed health check, nonzero job
exit or expiry of that condition's explicit `--wait-timeout` warns and
allows startup. The final `--wait` still requires the selected services
to be ready. A skipped one-shot job must exit successfully within that
separate window. Undefined services, transport failures and errors
creating or starting containers still abort the operation.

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
existing stopped services in dependency order. Selecting a service includes
its transitive dependencies, including service namespace joins. Start checks
health and successful completion conditions even for running providers.
Missing required providers fail the check. Missing optional providers warn.
A failed check leaves resumed containers in place. If the project has
no containers, start fails unless all selected services have zero scale.
A missing service alongside an existing project is skipped unless a
required health or completion check needs it.
With Docker Compose 5.8.1's `start --wait`
(`cmd/compose/start.go`, `pkg/compose/start.go`), Wick waits for running
or healthy status of selected existing containers, including already running
replicas. It preserves IDs and leaves containers available on readiness
failure. A positive `start --wait --wait-timeout SECONDS` limits the final
readiness phase across the selected replicas after existing containers have
started. Zero and negative values retain Wick's default readiness watchdog.
Each dependency condition gets a fresh timeout even without `--wait`.
Completed jobs that passed their condition need no running-state check.
Run `python3 -B src/wick/harness/compose_start_wait_test.py PATH_TO_WICK`
to check the native CLI through a disposable engine socket. Append
`--live` for a guest-backed health and retention check using a signed runtime.
`wick compose restart [--no-deps] [SERVICE...]` also restarts running services.
An explicit restart also follows `depends_on.*.restart: true` to active
dependents, unless you pass `--no-deps`. On those edges, Wick waits for
the requested health or successful exit condition before restarting the
dependent. A required failure stops propagation and leaves previously
restarted containers available for inspection. Explicitly selected services
retain dependency order. During `up`, replacing a dependency restarts
running dependents that opt in. Adding a replica alone leaves those dependents running. Start and restart neither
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

Set `domainname` to append a DNS suffix to the Linux hostname and
`/etc/hostname`. The combined name, including the dot, must fit in 64
bytes. The local address in `/etc/hosts` accepts both names. Inspect
reports the hostname and domain separately.

```yaml
services:
  app:
    image: alpine
    hostname: web
    domainname: example.test
    dns_search: [svc.example.test, example.test]
    dns_opt: ["ndots:1", "timeout:2"]
```

`dns_search` accepts one suffix or a list. `dns_opt` takes a list and
replaces the default resolver options. Each list accepts 32 distinct
entries. Wick keeps the first occurrence across merged files. The rendered
resolver file must fit in 1536 bytes. These settings preserve private
service lookup through Wick's DNS server.

Compose drops empty DNS servers and keeps distinct addresses in file order.
Config preserves longer lists and IPv6 addresses for inspection. At launch,
use `dns` with one IPv4 address or up to three addresses. Private
networks keep Wick's resolver in `/etc/resolv.conf`. Service names,
network aliases and links resolve locally. Unmatched qualified names
use the configured UDP servers in order, sharing a 2.5 second timeout.
Single labels stay local. Standalone containers use the addresses
directly. The network mode controls which destinations are reachable.
Resolver settings cannot be combined with mounts over `/etc/resolv.conf`
or `/etc`. The disposable VM test `src/wick/harness/compose_dns_test.py`
uses two different loopback servers to check isolation, failover,
link precedence and restart.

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

Shutdown defaults to 10 seconds. Compose truncates nonnegative
`stop_grace_period` durations to whole seconds for the Engine's
`StopTimeout`. For example, `1s900ms` becomes one second and `900ms`
becomes zero. The guest supports 0–30 seconds. Use `-t SECONDS` or `--timeout=SECONDS` to override the grace period
for stop, restart, down or replacement and rollback during up. Zero forces
immediate termination. Run `python3 src/wick/compose/lifecycle_test.py SOCKET`
against a disposable pool with three free slots and Alpine available.

## Restart policies

The [service restart field](https://docs.docker.com/reference/compose-file/services/#restart)
controls what happens when a container process exits.

| Setting | Behavior within one pool session |
| --- | --- |
| `"no"`, `none` or omitted | Leave the container exited. |
| `on-failure` | Retry nonzero exits until stopped. |
| `"on-failure:3"` | Allow three retries after the initial launch. A zero limit means unlimited retries. |
| `always`, `any`, `unless-stopped` | Retry any application exit, including success. Explicit stops suppress both policies. |

Compose preserves restart policy strings in `config`. At creation it
maps `any` to `always` and `none` to `no`. Use a decimal retry count from
0 through 4294967295. As in Compose 5.8.1, an empty or nonnumeric
`on-failure:` suffix means unlimited retries. Wick rejects negative
counts and numeric overflow. One-off `compose run` containers retain the
service health check and skip automatic restarts, including with `-d`.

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
restart requires a pool container without auto-remove or a synchronized
workspace. Foreground Compose can attach stdout and stderr
before a first start or a start from a stopped root. On an automatic retry,
Wick closes the old process streams before publishing the exit. Compose
5.8.1 follows the next process through the logs endpoint. Automatic retries do
not propagate to dependent services.

## Open stdin

Compose spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md
`stdin_open`, maps to Docker Engine v1.52 `Config.OpenStdin`. With
`stdin_open: true`, detached services keep an open input pipe even when
no client is attached. An automatic retry or a stopped service start
creates a fresh pipe. With a matching host and guest, `compose attach`
wakes the writer on demand. Closing the input side of a late attachment
leaves the service pipe open and output available. Programs that wait
for EOF will continue waiting. Disconnect the client before attaching
another one. Foreground `compose run -T` still forwards EOF to the child.
This setting neither allocates a TTY nor routes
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
or `test: [NONE]`. An override with `disable: true` suppresses the inherited
command, even if the merged YAML retains it. Inspection and generated
projects preserve the disabled check as `NONE`. An empty test list inherits
the image command. Zero retries inherits the image threshold or uses
the default. Local launch supports up to 65535 retries and requires an
explicit `start_period` when setting `start_interval`. Offline configuration
can describe checks beyond these launch limits.
The default interval and timeout are 30 seconds each.
The start period defaults to zero, the start interval to five seconds and
the retry threshold to three. Compose accepts fractional and compound durations such as
`1.25s` and `100ms500us`. At launch, zero selects the default and nonzero
values must fall between 1ms and 24h. Inspection preserves nanoseconds.
The guest rounds up to the next millisecond for scheduling. Checks are limited to 32 command arguments and 2048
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
ones. Without `--env-file`, Compose reads `COMPOSE_ENV_FILES` from the
process environment. It skips empty entries in the comma-separated list.
An empty list falls back to automatic discovery, which skips directories
named `.env`.

`COMPOSE_DISABLE_ENV_FILE=true` disables automatic loading. Explicit files
from either source still load. The setting accepts Go boolean spellings
such as `1`, `t`, `true`, `0`, `f` and `false`. If a discovered `.env` disables
loading, its `COMPOSE_*` settings still guide discovery and ordinary values
are excluded from project interpolation.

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

Wick retains its existing field, type, path, and resource limits.
See [Profiles and service selection](#profiles-and-service-selection)
for positional arguments and list flags.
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
ports and booleans. Long-form mounts still validate the option names and
types for bind, volume, tmpfs and image mounts. Raw output preserves `x-`
metadata and defaults `create_host_path` to true inside an explicit `bind`
mapping. Normal loading drops mount metadata and rejects bind options on
named volumes. Repeated list keys take the last value at the first
position. The normalized project name supplies a bare `COMPOSE_PROJECT_NAME`.
Other bare service environment names stay unresolved. Bare build
arguments and null argument values drop out unless you also specify
`--no-normalize`. Explicit empty assignments such as `MODE=` survive.
The command skips service environment and label file resolution,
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
supported subset remain incomplete.

Raw config checks resource field names and YAML types while preserving
`x-` metadata on networks, volumes, secrets and configs. Repeated network
labels keep the last value at the first key position. Other resource
label lists keep their original entries until typed decoding.

Combine `--no-interpolate` with `--no-normalize` to inspect unexpanded
hook declarations before inheritance. This also skips generated resource
names, default networks, implicit dependencies from links, namespaces
and `volumes_from`, and the default Dockerfile. Short mount syntax still
cleans the target path. Long syntax retains its original target.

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
Paths resolve from the Compose file directory. A service file named `-`
is a regular file. Omit `format`, set it to an empty string or specify
`format: .env` for the standard parser. Later files win, followed
by `environment` in mapping or list form. Standard files support comments,
`export`, quotes, multiline quoted strings, variable references and common
double-quoted escapes, including three octal digits after `\0`. Quoted
values preserve embedded CRLF and may be followed by another assignment
on the same line. Keys accept Unicode 17 letters and numbers. Interpolation
still uses ASCII variable names. To check the generated ranges from the
repository root with Go 1.27, run
`go run src/wick/compat/compose/unicode.go | cmp - src/wick/compose/unicode_generated.zig`.
Standard files accept bracketed keys such as `ARRAY[0]`. In unquoted
values, a space followed by `#` starts a comment after leading whitespace
has been removed. Single quotes keep values literal. Use
`{path: app.env, format: raw}` to preserve text after the equals sign,
including quotes, dollar signs and inline comments. Raw keys can include
punctuation such as `:`. Spaces and tabs in a raw key, including directly
before `=`, are invalid. Raw lines must be shorter than 64 KiB.
Wick rejects NUL bytes, including escaped NULs. Only a missing file
is tolerated by `required: false`. Files shared across services are read
once per invocation and expanded independently.

Config normally includes resolved environment values and escapes dollars for
a subsequent Compose read. `config --no-env-resolution` retains service file
descriptors without reading those files. It preserves custom format names.
Wick checks for a supported parser when it reads an existing file, so a
missing optional file can declare any format. Project interpolation still runs.
Build, ps, down and config --services skip service environment file reads.
Config selectors still validate active label files.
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

## Manual Compose jobs

With Engine API 1.52, `wick compose run backup` starts a one-off container
for the named job. Use `-d` to detach or `--rm` for automatic cleanup.
A job can be targeted explicitly even if its profile is inactive.

```yaml
jobs:
  backup:
    image: alpine
    command: echo backup
    profiles: [maintenance]
    triggers:
      manual: true
      schedule:
        - cron: "0 1 * * *"
          timezone: UTC
          concurrency: forbid
          missed_fires: skip
```

Declare at least one trigger. Setting `manual: false` blocks explicit runs.
Schedules are preserved in config output. Engine 1.52 has no job scheduler,
so Wick never starts a job on a timer or as a service during `up`.
Job and service names must be unique. Jobs can extend other jobs in this
file or another local file. Use `--profile maintenance config --images` to
include the example image. Build-only jobs use `PROJECT-JOB` or, with
`--compatibility`, `PROJECT_JOB`. Jobs are omitted from `config --services` and
service hashes. Compose 5.8.1 emits a redundant job `name` in YAML that
fails its schema validation on reload. Wick uses the mapping key alone.

## Compose Bridge transformation images

`wick compose bridge transformations list` (alias `ls`) lists local images
labeled `com.docker.compose.bridge=transformation`. Use `-q` for names or
`--format json` for image summaries. No Compose file is required.

`wick compose bridge transformations create -f demo/transform ./example`
writes a Dockerfile and the image's `/templates` files into a new directory.
The source must be a local tagged image. Omitting `--from` selects
`docker/compose-bridge-kubernetes`. Wick reads image layers without starting
the image or fetching missing images. It accepts regular files in raw or
gzip layers, up to 512 template files and 8 MiB across layers, with a
256 MiB expanded image limit. Links and whiteouts affecting templates
are unsupported. Review templates before building or running them.
Bridge commands, including `convert` and `ls`, reject enabled dry runs
before contacting the Engine, matching Docker Compose v5.8.1. Explicit
`--dry-run=false` runs the command normally.

`wick compose bridge convert -o out` runs the default transformer
`docker/compose-bridge-kubernetes` in a volume-enabled pool. It pulls
missing images. Repeat `-t IMAGE` to run up to eight transformations in
order. Each receives the normalized project as `/in/compose.yaml` and
optional `--templates DIR` files under `/templates`. Inputs must fit eight
read-only files totaling 4096 bytes. The transformer sees resolved project
values including environment data. Choose trusted images. As in Docker
Compose 5.8.1 the transformer receives `LICENSE_AGREEMENT=true`.

The guest runs without networking or host binds. Wick reads regular
files under `/out` from the retained container, removes the container and
validates the generated paths before writing output. Output archives
together must fit 16 MiB. Links and hidden paths are rejected. Use an
empty or new destination, or `-y` to replace matching files. Wick keeps
unrelated files and does not prompt interactively. Later transformations
replace earlier results with the same path. Dry runs are unsupported.
Conversion inspects each service image and merges its exposed port numbers
with `expose` and published targets. Missing explicit images are pulled.
Build-only services use the generated image name and warn if it is absent.
The transformer receives config content from environment variables and
regular UTF-8 files beneath the project directory. Symlinks are rejected.
Secret references remain descriptors. Wick does not send secret contents
through the ordinary config channel.

## CLI plugin integration

The hidden `docker-cli-plugin-hooks` command accepts opaque Docker CLI
notifications without opening the project or Engine. Compose 5.8.1
advertises no hooks. Place `--verbose` before a runtime command to print
project and service counts and the parallel limit to stderr. Quiet and
JSON progress modes suppress this summary.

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
   syntax. Docker Compose 5.8.1 matched 79 projects
   and 53 invalid inputs. Keep checking the same release when changing Wick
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
build dependencies and container reconciliation. Wick executes a generated
Bake graph through its native BuildKit client.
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
A multi-platform consumer can use an unpinned base. Wick builds a separate
OCI layout for the required architectures and reuses it across matching
consumers. Only the original service targets receive image tags, push
settings and cache exports. An explicit base platform stays pinned.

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
  resolved arguments. Printed target names replace dots with underscores and
  add trailing underscores on collisions. Linked contexts refer to these
  names. Dockerfile paths resolve against each build context. The preview
  includes platforms only when configured, including `DOCKER_DEFAULT_PLATFORM`.
  Keep secrets out of build args. A real build needs the
  private Wick endpoint. Builder selection uses `build --builder NAME`,
  then BUILDX_BUILDER, then wick-native.
- Bake targets and built images include `com.docker.compose.project`,
  `com.docker.compose.service` and `com.docker.compose.version`. Compose
  sets these after copying user build labels, leaving YAML input intact.
  A bare build label sets an empty value. Explicit empty arguments and
  labels reach BuildKit, and repeated tags appear once.
- `build [SERVICE...]` builds selected targets without changing containers.
  By default it selects all buildable services. Named targets always include
  linked build inputs. `--with-dependencies` adds transitive runtime
  dependencies. `--pull` refreshes base images and `--no-cache` bypasses
  cached steps. Repeat `--build-arg KEY=VALUE` to override YAML values. A bare
  `--build-arg KEY` takes its value from the project environment. If the key
  is absent, it removes the YAML argument so the Dockerfile default applies.
  Use `--build-arg KEY=` to send an empty string. Write `$${HOME}` in YAML
  to keep `${HOME}` literal in build arguments or an inline Dockerfile.
  The Bake preview doubles the dollar sign for HCL. BuildKit receives
  the original expression without another variable lookup.
- `build --push` exports each selected service with an explicit `image:`
  to its registry, including additional build tags. Services without an
  explicit image load locally when they target a single native platform. This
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
  the command. Linked `service:` inputs are checked before their consumers.
  A shared dependency is checked once. Lint produces no image, so its named
  context is empty. Checks cannot see image metadata from a linked build.
  For an SSH Git source, lint needs to fetch the Dockerfile. Grant
  `--ssh default` or set `build.ssh: [default]` on that service.
  Only the default agent is available for this checkout. Local contexts
  require no SSH grant for lint, even with SSH mounts in RUN instructions.
  The worker must retain BuildKit build history for the lint result.
  Run `src/wick/harness/compose_build_check_test.py WICK --offline` to check
  selection and cycle rejection without a worker. The disposable sockets
  in `src/wick/harness/compose_build_linked_test.py` verify lint requests,
  exporter suppression and warning propagation across independent groups.
- `up -d` uses local images and builds missing buildable services directly,
  including services with an explicit image. This is Wick's local-first
  policy. It skips context reads and Buildx entirely on a local hit. Use
  `--build` after a source edit or set `pull_policy: build`. The other
  accepted policies include `missing` (`if_not_present`), `never` and `always`.
  In YAML, use `daily`, `weekly` or `every_2d3h15m` to check a tag after
  an interval. The units are weeks, days, hours, minutes and seconds
  (`w`, `d`, `h`, `m`, `s`). `refresh` requests an immediate check.
  Wick uses the local tag file's modification time. A successful pull
  refreshes it even if the digest stays the same. A failed pull leaves
  the previous time intact. Missing or unknown ages trigger a check.
  Explicit `compose pull` bypasses the interval unless a CLI policy
  overrides it, following [Compose 5.8.1 pull.go](https://github.com/docker/compose/blob/v5.8.1/pkg/compose/pull.go).
  Compose-go v2.17.0 `ServiceConfig.GetPullPolicy` uses the interval in
  `pull_policy`. The separate `pull_refresh_after` string passes through
  config and service hashes without changing the schedule.
  Use `up --pull POLICY` or `run --pull POLICY` to override the selected
  services and dependencies. `always` refreshes explicit image references
  before reconciliation, so equal digests reuse running containers and
  changed digests trigger replacement. An explicit `--pull=missing` also
  tries a missing published buildable image before building it. A failed
  refresh can fall back to a local build when building is enabled.
  With `never`, a missing image needs an explicit build or prior load.
  `--no-build` requires an available image following any requested pull.
  A build without an image gets the project-service tag and is never pulled
  by startup.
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
[`secrets`](#build-secrets), `ssh`, `network: none` or `network: default` and `platforms`.

Typed config drops empty additional contexts, stage lists and host mappings.
Raw config preserves empty collections and `x-` metadata. Build execution
requires a nonempty path or reference for each named context. Config can
display custom network and isolation names that Wick cannot launch.

For a multi-platform image, set `build.platforms: [linux/amd64, linux/arm64]`.
The bundled builder runs AMD64 steps with its QEMU helper. A service’s
explicit `platform` must appear in that list. An explicit build keeps the
list in order. Use `compose build --push` with a service `image` to publish
the result. Without push, multi-platform and AMD64-only builds leave the
result in BuildKit’s cache. The printed single-platform Bake plan follows
Compose’s Docker output convention. Wick skips local loading for AMD64.

Startup builds select a single native platform (`linux/arm64` or
`linux/arm64/v8`). Wick cannot launch AMD64 services. With no platform
specified, builds default to ARM64 unless `DOCKER_DEFAULT_PLATFORM` is set.
See [AMD64 execution](BUILDER.md#amd64-execution) for worker requirements.

Builds accept explicit `isolation: default`, `privileged: false` and
`entitlements: []`. For offline inspection, `config` preserves host networking,
privileged builds and up to 64 explicit entitlements. `build --print`
also adds `security.insecure` for privileged builds and `network.host`
for host networking unless already listed. Wick rejects selected targets
requesting these privileges or any nonempty entitlements before solving.
Windows isolation modes remain unsupported.
Builds also support `cache_from` and `cache_to` (registry references, local
stores and inline export), `no_cache_filter` (one stage or a list),
`shm_size`, `ulimits` and `extra_hosts`. For multiple addresses, use
`extra_hosts: {mirror: [192.0.2.20, 192.0.2.10, "::1"]}`. Build previews
join each name’s addresses with commas in declaration order. The BuildKit
request sends a separate entry for each IP. Build previews preserve
`host-gateway`. The bundled builder resolves it to its NAT gateway
(`10.73.0.1`), separate from the service bridge. This does not enable Mac
loopback forwarding. With `BUILDKIT_HOST` set, supply a literal address for
the external worker.
Full `no_cache` overrides stage filters. Local cache directories resolve
from the project directory. Review cache export destinations before building.

Use `cache_to: ["type=local,dest=./cache,tag=dev"]` and
`cache_from: ["type=local,src=./cache,tag=dev"]` to share a named cache.
Each export replaces that tag and keeps other entries in the OCI index.
An explicit import digest takes precedence over the tag. The default tag
is `latest`, including older single-entry Wick caches without an annotation.
A missing cache directory gives a cold build. An existing index without the
requested tag produces an error. Config and build previews preserve additional
backend descriptors such as `type=gha`. Wick rejects those before solving.
These settings apply to build steps. Runtime limits are configured separately.
Git and HTTP(S) build contexts are fetched by the BuildKit worker. Use a
worker with network access and Git support for Git sources. For Wick's
bundled worker, [provision a fresh disk with `--with-git`](BUILDER.md#git-build-contexts).
A Dockerfile
path such as `docker/App` stays relative to the remote source. An inline
Dockerfile travels separately. Additional contexts accept HTTP(S), Git
and `docker-image://` references alongside local paths and service links.
Use `./github.com/...` for a local directory that resembles a Git URL.
Pass SSH agents explicitly for private Git sources. Keep credentials out
of URLs because previews and build diagnostics can display them.
Privileged builds remain unavailable.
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
paths and variable names.

For secrets and configs, `config` accepts `external: true` and uses the
declaration key unless you set `name`. The legacy `external: {name: shared}`
form also works. Local startup rejects external grants, even if the
declaration includes a file or environment variable. Builds reject selected
external secrets before solving. Wick preserves `template_driver` and
secret `driver` and `driver_opts` as metadata. It runs no plugins and
performs no additional template expansion.
See the [Compose build specification](https://docs.docker.com/reference/compose-file/build/#secrets).

## File-backed configs

```yaml
services:
  api:
    image: alpine
    configs:
      - source: settings
        target: /etc/app.ini
configs:
  settings:
    file: ./app.ini
```

Short syntax `configs: [settings]` mounts the file at `/settings`.
Wick uses a read-only file bind. The normal host sharing rules and mount
count limit apply. The source must already be a regular file at startup.
Configuration and offline planning do not need the file contents. A config
can specify a custom `name`.

### Inline and environment configs

For small text files use `content: |` with an indented block, or
`environment: APP_CONFIG` to read a project variable at launch.
`compose config` prints the variable name. The managed engine receives
the resolved text as ordinary launch metadata, and a content change
updates the service recreation hash. Use secrets for credentials.

Wick mounts up to eight files with a combined 4096 bytes of content from
private guest memory, read-only with default mode 0444. The encoded create request
must also fit the service size limit. Target paths must be absolute and
cannot overlap another mount or protected system paths.

For inline and environment configs, use long syntax such as
`{source: settings, uid: "1000", gid: "1001", mode: "440"}`.
Owner and group default to root. File-backed configs retain the source
file's ownership and permissions. Configs and secrets interpret quoted
modes as octal and plain numbers such as `420` as decimal. A leading zero
also selects octal. Offline config rendering preserves unsigned 32-bit
modes, named owners and relative config targets. Launch requires numeric
owners, absolute config targets and only the low nine permission bits. Inline
configs with execute bits can run. Their mounts remain read-only, with
device access and set-ID behavior disabled.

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
up to eight private bridges, [local TCP and UDP ports](#local-tcp-and-udp-ports) and up to eight mounts per service. Projects sharing a bridge must agree on its name and have distinct service aliases. Service names must meet the [local DNS rules](#network-scoped-aliases), container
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

`wick compose config --lock-image-digests` writes a YAML override for service and job images.
Use `--format json` for JSON or `-o FILE` to save the lock. Active profiles and
selected services determine the override. Tagged image names are resolved to
registry manifest or index digests, repeated references share a lookup, and
already pinned images and build-only services need no registry request.
The Engine v1.52 `DistributionInspect` route fetches only the manifest root
from Docker Hub or GitLab.com. Platform inventory is currently empty and other
registries remain unsupported by the local engine. A failed lookup leaves the
output destination untouched. The lock can be supplied as a second Compose file.
Lock overrides cover services, active jobs and their image mounts. A second
`pre_start` list would append hooks on merge, so Compose and Wick omit it
and warn when the hooks use images. Use `--resolve-image-digests` for a
full project with pinned hook images and hook image mounts.
With `--no-interpolate`, hooks still inherit parent fields unless
`--no-normalize` is set. This raw mode resolves hook images and leaves
hook volume sources unchanged. See Compose 5.8.1 `cmd/compose/config.go` and `cmd/compose/publish.go`.

### Publishing a project

`compose publish -y org/project:v1` uploads the original YAML, including
comments and literal secrets. Review every input before confirming. Wick
requires `-y` or `--yes` for uploads. Use `--dry-run` to validate the project
and target offline. All profiles participate. Services and jobs with
`build` need an explicit `image`. Before uploading the project or resolving
digests, Wick attempts to push each buildable service's local image and
`build.tags` to their named registries. Review those destinations too.
As in Compose 5.8.1, a failed individual push warns and processing continues.
Jobs, digest pins and direct BuildKit exports need published images if
the operation resolves or copies them. Wick tries OCI 1.1 first.
A project manifest rejection with HTTP 4xx, excluding 401, 403 and 407,
triggers one OCI 1.0 retry. Set `--oci-version 1.0` or `--oci-version 1.1`
to pin the format and disable retries. `--resolve-image-digests` adds an image lock override.

`--with-env` includes service and job `env_file` contents verbatim and
rewrites their paths in the unexpanded project. Missing optional files
receive an opaque name without an uploaded layer. Only regular files beside the first
Compose file are supported, up to 64 KiB each. Project interpolation values
are never copied from the shell. The artifact has a 2 MiB input limit and
63 layers. Wick bundles local `extends.file` sources, including nested
references, once per filename. These layers include the entire file,
including comments and unrelated services. Review them before using
`-y`. Use literal sibling filenames without symlinks for publication.
Other referenced files are not bundled.

`compose publish --app -y org/project:v1` copies service and job images
from their source registries, including inactive profiles. Check every
image before confirming. A private image becomes readable by anyone with
access to the destination repository. Each service and job needs an
explicit image available from its registry after the push step. Wick does not run a build.
It resolves tags once, adds a digest lock, copies nested image indexes
and verified layers, then publishes an OCI index referring to the Compose
manifest. The destination tag is written last. A failed copy may leave
untagged content. Use `--dry-run` to validate references offline.

Limits are 128 image references, 128 MiB per blob, four nested index
levels, 64 children per index and 32 layers per manifest. The copy budget
is 2,048 objects and 4 GiB including manifest buffers. The application
index includes service and job images, excluding pre-start hooks and
image mounts. An HTTP source must match the explicitly approved loopback
destination authority.

Docker Hub and GitLab use HTTPS. For anonymous
testing only, use `publish --insecure-registry 127.0.0.1:PORT/org/project:v1`
or specify the exact loopback authority with global `--insecure-registry`.

Run `python3 -B src/wick/harness/compose_lock_image_digests_test.py zig-out/bin/wick`
with Docker Compose 5.8.1 to compare the override against a disposable socket.

### Cgroup parent

Service `cgroup_parent` accepts the same managed-pool cgroupfs paths as
[container create and run](DETACHED.md). It is preserved in config, included
in the service hash and sent on up and one-off run. Changes recreate
the targeted service.

With `cgroup: private`, the guest joins the service cgroup before creating
the namespace. The main process, exec commands and health checks see
`0::/` in `/proc/self/cgroup`. Parent placement and resource limits remain
in effect. With `cgroup: host` or no selection, processes see the path
in the Linux guest. Changing the mode recreates the affected service.
Run `python3 src/wick/harness/compose_cgroup_test.py /opt/homebrew/bin/wick`
to check both modes, restarts, one-offs and selective recreation.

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
