# Wisp and Wick product roadmap

See [Wick CLI progress](PROGRESS.md) for the terminal design and delivery order.

## Local runtime

Build the pinned kernels once with `zig build kernel-stream kernel-builder`
using an ARM64 BuildKit worker and the Zig bootstrap client, or extract the matching release kernel
bundle and pass `-Dkernel-dir=/absolute/path`. Run
`zig build wick-runtime -Dmanaged -Doptimize=ReleaseSafe` and
`zig-out/bin/wick engine doctor`. The CLI finds helpers in `zig-out/libexec`
and both verified images in `zig-out/share/wick`. Use `wick-components`
only for compilation checks without kernels.

### Planned user configuration

- Use `~/.config/wick/config.yaml` and reuse Wick’s existing YAML parser.
  Keep runtime data, sockets and credentials under `~/.wick`. Migrate
  `~/.wick/settings.json` without losing CPU, memory, disk or idle settings.
- Support a configurable list of Mac mount roots with independent read-only
  and writable permissions. Define override precedence and validate the
  whole file before changing a running engine. Test restricted roots, invalid
  YAML and upgrades with existing settings.
- Support simultaneous independent Compose bridges with isolated DNS and
  repeated service names. Verify two projects with default networks and
  distinct Mac bind mounts can start and stop independently.

## Choosing the next Docker CLI feature

Docker CLI compatibility is the primary compatibility backlog. Use the
[Docker feature work items](CLI.md#docker-feature-work-items) to select a
coherent workflow. The generated [inventory](COMPAT.md#command-reference)
provides the command and flag details for each feature.

1. Prioritize a reported failing Docker workflow, then the next open feature
   in the backlog. Include aliases and related commands in the same pass.
2. Compare behavior with pinned Docker CLI 29.10.2 and Engine API v1.52.
   Trace both the native Wick command and the stock Docker CLI against
   Wick's engine socket. Identify existing support before adding behavior.
3. Implement and validate the feature, including malformed values,
   combinations, output, and cleanup. Use offline socket fixtures and a
   disposable managed runtime as appropriate. Record runtime paths that
   still need verification.
4. Update the registrations, generate the reports, run the relevant quality
   checks, and update the feature's remaining work in CLI.md.

## Choosing the next Compose feature

Group Docker CLI and Compose work by shared behavior. Check all command
paths, aliases and short flags that use that behavior in the same pass.
For parallel worktrees, pick features that touch different subsystems.

When the request is simply “work on Compose compatibility”, pick one gap
and implement it through to a working container. A reported failing project
comes first. Otherwise check [the generated inventory](COMPAT.md) against
the current code and prefer a common local workflow where Wick already
implements part of the behavior. Skip [deliberately unsupported features](COMPAT.md#deliberately-unsupported-features)
when picking gaps. Skip Deploy expansion and Docker Model Runner, including
Compose `models` declarations and `config --models`.

[Read-only roots](COMPOSE.md#read-only-root-filesystems) are implemented.
Run `python3 -B src/wick/harness/compose_read_only_test.py PATH_TO_WICK`
with a signed runtime to check root protection, writable volumes, selective
replacement and the matching run and create flags.

1. Start with a small reproducer. Run `task compat:check` for the baseline.
   For a CLI gap, inspect
   `python3 -B src/wick/compat/inventory.py --compose --command up`
   with the relevant command substituted.
2. Follow a similar field such as `hostname` through `src/wick/compose/model.zig`
   and `plan.zig` to container creation and inspect. Check overrides, invalid
   input, offline planning and commands that only need project metadata.
   For flags, edit the command JSON under `src/wick/compat/registrations/`
   (including `allow_false` for explicit false) and run `task compat:generate`.
3. Add configuration parity cases to `src/wick/compose/compare.py` for file
   changes and a runtime regression under `src/wick/harness/`. Use a disposable engine
   and test startup, inspect, a second unchanged up, replacement and down.
   Report any untested runtime paths separately.
4. Update `src/wick/compat/policy.py` and follow the
   [evidence and report workflow](CLI.md#when-changing-compose).
   Review the generated diff, document remaining limits in [COMPOSE.md](COMPOSE.md)
   and run the quality checks in [AGENTS.md](../AGENTS.md). The README
   scores include partial support. A higher score alone is insufficient.

## Project compatibility priorities

Use the [compatibility inventory](COMPAT.md) as acceptance cases. Keep
project names and registry credentials out of public fixtures. A CLI route
alone does not establish engine support.

- Verify Docker Engine /info and /version with
  `python3 src/wick/harness/engine_info_test.py zig-out/bin/wick`. Check the
  running VM through Docker context, explicit socket and Wick, including
  pending configuration changes, paused containers and shared image tags.

1. Exercise the development stack with multiple files, YAML merges, nested
   defaults, profiles, env files, secrets, health and completion dependencies.
   Start with existing config, build, detached up, ps, logs, exec, run and
   teardown. Verify version, builds and pulls with
   `python3 src/wick/harness/compose_images_test.py zig-out/bin/wick`.
   Verify startup pull overrides with
   `python3 src/wick/harness/compose_pull_policy_test.py zig-out/bin/wick`.
   Verify profile selection, overrides, forced recreation and orphan cleanup
   with `python3 src/wick/harness/compose_orphans_test.py zig-out/bin/wick`.
   Run `python3 src/wick/harness/exec_tty_test.py zig-out/bin/wick` for Docker and
   Compose terminal exec, resize, interrupt and terminal restoration.
   Verify [Develop watch](COMPOSE.md#develop-and-watch) with
   `python3 -B src/wick/harness/compose_watch_test.py zig-out/bin/wick`.
   Verify large-file sync in the managed guest. For disposable socket
   coverage run `compose_watch_sync_test.py` and `compose_menu_test.py`
   from the same harness directory with the client path. These cover
   streaming, filters, foreground logs and standalone Watch actions.
   The curl fixture uses 8080. Check private port 80 binds, hostname
   consistency and log reopening with `src/wick/harness/ephemeral_test.py`.
2. Extend Docker lifecycle tests for ephemeral loopback ports and
   templates. Use disposable resources. Verify local image policy and registry
   refresh with `python3 src/wick/harness/run_pull_policy_test.py zig-out/bin/wick`.
   Verify age-filtered system pruning with
   `python3 src/wick/harness/system_prune_test.py zig-out/bin/wick`.
   Run `python3 src/wick/harness/exec_user_test.py zig-out/bin/wick` for Docker
   and Compose exec identities and `python3 src/wick/harness/exec_stream_test.py zig-out/bin/wick`
   for bidirectional input, output and logs.
   Verify one-off entrypoint overrides with
   `python3 src/wick/harness/compose_entrypoint_test.py zig-out/bin/wick`.
   Verify one-off names, labels and cleanup with
   `python3 src/wick/harness/compose_run_metadata_test.py zig-out/bin/wick`.
   Verify command environment inheritance and files with
   `python3 src/wick/harness/compose_command_env_test.py zig-out/bin/wick`.
   Verify Docker run, create and exec environment files with
   `python3 src/wick/harness/docker_env_file_test.py zig-out/bin/wick`.
   Verify effective command inspection over the stock Docker CLI and native Wick with
   `python3 src/wick/harness/inspect_command_test.py zig-out/bin/wick`.
   Verify optional container filesystem sizes and lifecycle accounting with
   `python3 src/wick/harness/inspect_size_test.py zig-out/bin/wick`.
   Run `python3 src/wick/harness/copy_test.py zig-out/bin/wick`
   with a signed runtime to verify Docker cp for regular files and nested
   directories, numeric ownership with `--archive` (`-a`), source links with
   `--follow-link` (`-L`), stopped roots,
   restart persistence and rejected uploads. The offline
   `copy_archive_cli_test.py` checks flag routing and host ownership using a
   disposable socket, including `--quiet` (`-q`) in both copy directions and
   with stdin and stdout archives. Wick already copies silently. Docker CLI
   29.10.2 `cli/command/container/cp.go` uses explicit `--quiet=false` to
   request progress output, which remains unsupported in Wick.
   The pool handles one archive at
   a time with a 16 MiB budget including framing. Archive copy preserves file
   and directory IDs where the destination filesystem permits ownership changes.
   Following an explicit source link copies its regular file or directory target.
   Unfollowed links, links within archived directory trees, link destinations,
   global PAX ownership records, larger transfers and containers before first
   start remain unsupported.
   Run `python3 src/wick/harness/list_filters_test.py zig-out/bin/wick`
   for Docker ps filters and latest-container selection across running and exited slots.
   `python3 src/wick/harness/container_latest_test.py zig-out/bin/wick`
   compares latest flag routing and precedence with the pinned Docker CLI using
   a disposable socket. Name and ID patterns
   handle substrings, anchors and `.*`. Full regex syntax and image ancestry
   beyond the recorded image remain open.
   Verify exposed and automatic published ports with
   `python3 src/wick/harness/docker_exposure_test.py zig-out/bin/wick`.
   Context and login use Docker's configuration. Context selection does
   not change Wick's managed engine routing.
3. Verify [local Bake plans and exports](BUILDER.md#local-bake) with
   `python3 src/wick/harness/bake_plan_test.py zig-out/bin/wick` before live tests.
   The four project command forms passed on representative HCL. The project's
   actual definitions and Dockerfiles still need a trial. Keep expression
   parsing and source diagnostics independent of target inheritance, matrix
   expansion and exporter selection. Verify managed builder selection with
   `python3 src/wick/harness/builder_profiles_test.py zig-out/bin/wick`.
   The docker-container spelling maps to a shared remote worker.
   Separate per-builder workers and direct Docker plugin creation remain open. Verify
   AMD64 RUN and multi-platform output with `src/wick/harness/amd64_test.py`
   and authenticated pushes with `src/wick/harness/buildx_registry_test.py`.
   Test Dockerfile.playwright and its browser dependencies separately from Alpine shell commands.

## Registry credentials

Wick reads and updates Docker CLI 29.10.2 configuration for login, logout and credential lookup, including
`DOCKER_CONFIG`, `auths`, `credsStore` and `credHelpers`. The engine accepts
Docker Engine v1.52 ImageCreate username/password auth for Docker Hub and
registry.gitlab.com. GitLab access tokens occupy the password field.
Only fixed HTTPS authorities may receive credentials. See
[Docker login](https://docs.docker.com/reference/cli/docker/login/) and
[GitLab registry authentication](https://docs.gitlab.com/user/packages/container_registry/authenticate_with_container_registry/).
The [fixture](../src/wick/harness/registry_test.py) exercises Docker configuration
with a mock login endpoint. A live private project, pushes, identity tokens,
and self-managed registries remain unverified or unsupported.

## Installed Wick runtime

The first public bottle (v0.1.0) contains the client and diagnostic.
The next release includes the signed Wisp-backed engine, Linux images and
on-demand builder. Require a fresh-home run of the [installed test](../src/wick/harness/installed_test.py)
on Apple Silicon in addition to the offline Homebrew test.

```sh
brew install braheezy/tap/wick
wick run --rm alpine echo "hello from wick"
```

The local launcher owns initial storage, process lifecycle, the Docker
socket and readiness. The engine still shares its boot implementation
with the signed Linux probe. Separate the remaining trial parsing from
the production entry point as the boot interface evolves. Keep project
grants explicit. Future work includes project-scoped automatic discovery
and extending the native flag and output-format coverage.
See [release and runtime checks](QUALITY.md#ci-and-homebrew-releases).

**Storage A–E implemented.** [Transport measurements](WORKSPACES.md#workspace-transport) favor staging small batches with the manifest. Shared pages remain experimental. [Parallel scans and session readiness](WORKSPACES.md#parallel-scans-and-session-readiness) reduced command latency. Full host discovery still dominates large command barriers. The [recent-file probe](WORKSPACES.md#recent-file-latency) met the 1 ms median and 5 ms p95 targets at 4,608 files. First edits and the 100,000-file tree remain slow. Track [native Compose support](COMPOSE.md) in parallel.

[Bidirectional workspaces](WORKSPACES.md#bidirectional-checkpoints) merge host and guest edits with both service slots stopped. Running watchers remain on [read-only follow](WORKSPACES.md#continuous-workspaces) or live binds.

```sh
docker run --rm alpine echo "hello from wisp"
```

Use the stock Docker CLI pointed at Wick. The first invocation must pull a real Linux ARM64 image. The second must reuse the cached image and warm VM. Both print exactly `hello from wisp` on stdout, exit zero and leave no container behind.

## Image management

[Wick image management](IMAGES.md) covers namespaced pulls, pinned manifests,
local metadata, Docker archive interchange, [disk reports and explicit pruning](IMAGES.md#disk-usage-and-pruning).
[Independent BuildKit exports](IMAGES.md#buildx-and-bake) passed with
stock Buildx, two parallel Bake targets, multiple tags and a pinned
Alpine build with RUN. The [native builder](BUILDER.md) now activates an
isolated BuildKit VM on demand and preserves cache across idle shutdown.
[Native Compose builds](COMPOSE.md#building-services) now plan linked
targets and reconcile services after loading. [Build secrets](BUILDER.md#build-secrets)
cover file and environment sources on direct and Compose builds.
[Runtime secrets](COMPOSE.md#runtime-secrets) cover private files and explicit
environment grants on PIPE pools. Next measure cold and cached
rebuilds against equivalent configurations and extend build input support.
Registry and CLI results below describe earlier probes.

## Core Compose compatibility first

Optimize for a developer opening a repository on an Apple Silicon Mac,
starting the stack, editing code, running tests and inspecting failures.
Keep production orchestration outside Wick's roadmap. Maintain
[service scaling and DNS](COMPOSE.md#replicas-and-dns) as regression
coverage. Native Compose rejects the Deploy Specification.

[Native Compose](COMPOSE.md) already handles commands, entrypoints,
[environment files and interpolation](COMPOSE.md#environment-files-and-interpolation),
[health checks](COMPOSE.md#health-checks), [job dependencies and shutdown](COMPOSE.md#job-dependencies-and-shutdown),
builds and secrets. Prioritize the remaining limits that prevent everyday
projects from running unchanged.

| Order | Local workflow | Acceptance criteria |
| --- | --- | --- |
| 1 | Publish multiple ports | [Implemented](COMPOSE.md#local-tcp-and-udp-ports). Verified five TCP mappings on three BusyBox services, host conflicts, listener rollback, independent restart, replacement and teardown. |
| 2 | Mount source and dependencies together | [Implemented](COMPOSE.md#service-mounts). Verified a project bind, a nested dependency volume, a config file, a writable subdirectory and two cache views. Tested live edits, restart, denied paths and partial setup cleanup. |
| 3 | Select local services | [Implemented](COMPOSE.md#profiles-and-service-selection). Verified profiles, explicit targets, transitive dependencies, `--no-deps`, isolated build inputs and preservation of unrelated containers. |
| 4 | Inspect and run commands | [Implemented for non-interactive commands](COMPOSE.md#inspection-and-one-off-commands). Verified `ps`, multi-replica `logs -f`, `exec` and `run --rm` with output, exit status, interruption and cleanup on a disposable pool. |
| 5 | Load project overrides | [Implemented](COMPOSE.md#project-overrides). Verified explicit file order, automatic discovery, interpolation per file, base-relative paths, stable plans and isolated service replacement. |

Compare normalized configuration with Docker Compose and exercise each
workflow on a disposable Wick pool. Track warm startup and edit latency.
Use a small web app, API and database as a shared end-to-end regression.

## Large local Compose projects

Prioritize these Wick workflows next. Use the [pinned schema](../src/wick/compose/compose-spec.json)
and compare synthetic fixtures with Docker Compose 5.8.1. No private project
file or real credentials are required. Keep configuration, plan and live
results separate. A field is complete when it affects the running workload
and survives inspect, recreation and cleanup.

| Order | Scope | Acceptance criteria |
| --- | --- | --- |
| 1 | [YAML fragments](COMPOSE.md#yaml-fragments) | Implemented anchors, aliases, `x-*` fragments and `<<`. Verify independent service overrides, merge order and bounded expansion. |
| 2 | [Labels and label files](COMPOSE.md#service-labels) | Implemented ordered label files and inline overrides. Verified list, inspect, ownership protection, restart, selective recreation and slot reuse. |
| 3 | [Named default networks and extra hosts](COMPOSE.md#named-default-networks-and-extra-hosts) | Implemented single-bridge sharing, conflict rejection and list or mapping host records. Verified cross-project DNS, inspect, teardown and restart. `host-gateway` reaches the Linux bridge address only. A real Mac loopback listener remained unreachable. |
| 4 | [Process identity and project files](COMPOSE.md#service-users) | Implemented non-root image and service users plus concurrent live project binds. Verified launch, exec, health, restart, ownership, selective replacement and mixed read-only and writable grants in a three-service VM. |
| 5 | [Restart policies](COMPOSE.md#restart-policies) | Implemented session-local policies for detached pool services. Verified retry limits, exponential backoff, writable root retention, DNS, health transitions, manual restart, stop during backoff and VM shutdown with a pending retry. |
| 6 | [Monitoring containers](MONITORING.md) | A project grant enables guest procfs, sysfs, a private cgroup and a read-only Docker API. Pinned ARM64 Datadog checks cover scoped discovery, tags, cgroup samples and removal. Stock image startup, continuous discovery, Datadog process collection, logs and telemetry remain open. |

Measure idle CPU and collection overhead as service count rises. Test
partial requests and peer disconnects during shutdown.

**Application profile regression.** Verified the [combined application
fixture](COMPOSE.md#cold-application-build-and-recovery) with an empty
image store, a fresh BuildKit VM, separate build and runtime secrets,
selective rebuilds, failure handling and HTTP service. Verified named
volume data and rebuilt image reuse after both VMs stopped. Verified [service PID sharing](COMPOSE.md#service-pid-sharing)
with private roots, restart policies, runtime secrets, selective replacement
and owner teardown. Verified [guest-wide PID access](COMPOSE.md#guest-host-pid-namespace)
with explicit grants, mixed private and host services, automatic and manual
restart, orphan reaping and direct Docker CLI access.

## Dev Container tooling compatibility

**Planned, unscheduled.** Run the Dev Containers CLI and VS Code Dev Containers
extension against Wick on macOS. Those tools own `devcontainer.json`, Features,
workspace trust and lifecycle hooks. Keep a native `wick dev` command family
and Dev Container orchestration out of scope.

Start with a disposable image-based project, then exercise Dockerfile and
Compose projects. Test the Docker CLI against Wick's engine socket and the
Wick CLI as the configured Docker executable separately. Record which commands
or API calls fail and fix those gaps in Wick's Docker, BuildKit or Compose support.

Verify first open, reopen, rebuild, command execution and shutdown. Check
workspace edits in both directions, file ownership, the effective user,
environment, forwarded ports and a successful test run. Include a Feature
and a lifecycle hook in the fixtures. Require explicit workspace trust
before running repository commands on the host.

## Storage milestones

Keep normal binds on VirtioFS, named volumes on guest ext4 and image
writes on OverlayFS. Select the synchronized backend explicitly in Wick.
[Design and acceptance tests](WORKSPACES.md#moving-the-coordinator-into-wick)
apply to each stage.

| Milestone | Exit criteria |
| --- | --- |
| A. Native workspaces | Zig host and guest coordinate read-only mounts before start and exec. Verify isolation, recovery, sibling progress, correct builds and latency. |
| B. Scale and persistence | Bound memory and descriptors at 4,608 and 100,000 files. Recover a versioned ext4 replica after interruption and restart. |
| C. Continuous synchronization | Verify editor saves and watcher delivery in long-running services. Measure idle CPU and save-to-observation p95. |
| D. Bidirectional synchronization | Persist a common base. Preserve concurrent changes, report conflicts and recover both endpoints after crashes. |
| E. Transport optimization | Profile transfer costs. Compare batching and shared memory against the same workloads and retain measured improvements. |

Target warm medians within 10% of guest-local storage, single-edit
propagation below 1 ms median and 5 ms p95, negligible idle CPU and
no silent data loss. Compare live binds separately against Kiri.

## Starting point

Wisp boots ARM64 Linux through Hypervisor.framework and has working block storage, guest control and read-only host exports. Wick has exercised a preloaded namespace fixture, concurrent jobs and streaming through a subset of Docker Engine API v1.52. Docker CLI 29.10.2 now runs Alpine through Wick’s private Unix socket.

Keep virtualization and devices in Wisp. Wick owns the Docker API, images and container policy. See [NOTES.md](NOTES.md) for architecture and [HISTORY.md](HISTORY.md) for prototype measurements and experiments.

## 1. Run a real image through Wick (verified)

**Live result.** Docker CLI 29.10.2, Engine API v1.52, Ubuntu ARM64 kernel 6.8.0-117-generic, ReleaseSafe. One named-socket run took 3.300 s for the first command including the Docker Hub pull and 77 ms for the warm command. Timings cover the Docker processes. Both printed exactly the expected line and exited zero. The trace showed one kernel boot, one pull and two auto-removed containers. The first command reported the pull on stderr and the second had empty stderr. The Linux ARM64 manifest for `alpine:latest` was `sha256:ca854714302d4ae20c984954864dd1e314230ddbf2164d78300429d975f9c306`.

Run `zig build wick-cli -Dwick=true -Dtree=true -Dfs-root=/absolute/scratch -Dfs-module=/path/to/virtiofs.ko -Doptimize=ReleaseSafe -- /path/to/Image --pull` with an existing scratch directory. The probe creates a disposable store and private socket. Omit `--pull` for a two-layer offline image that verifies defaults, overrides, whiteouts and private writes. Use `--connected` only when socket binding is unavailable.

**Recovery.** Named-socket checks also passed for missing executables and stderr (`--failures`) and a lost guest exit followed by a fresh VM (`--disconnect`). Wick retires the interrupted ID, returns 125 and never retries the command. The connected adapter also verified `--timeout`, `--overflow` and `--repeat`.

**Scope.** Anonymous Docker Hub official and [namespaced images](DETACHED.md#docker-hub-image-compatibility), multi-platform indexes and SHA-256 gzip layers. Sustained sessions share a verified image base by manifest digest with a private writable OverlayFS upper. One-shot probes still extract directly into tmpfs. The probe supports one foreground command at a time, UID/GID 65534, isolated networking, five seconds including extraction and one newline-terminated line of up to 24 bytes per stream. General OCI and Docker compatibility remain open.

## 2. Make Wisp independently usable (verified)

**Verified on Apple Silicon.** The [standalone example](EMBED.md) boots Linux twice without Wick. Diskless boots passed at 192 MiB. File-backed writes and flushes survived VM and disk remapping at 384 MiB in Debug and 256 MiB in ReleaseSafe. Startup rollback, device reset and shutdown with a pending write passed. Separate builds produced identical DTB and initramfs bytes. Wisp now owns board dispatch for both the example and the existing probes.

**Multi-vCPU verification.** Standalone Linux booted with one through four CPUs. PID 1 ran on each CPU before issuing I/O and powering off from the last CPU. A four-CPU run recovered from partial startup and shutdown with pending disk I/O, then completed 20 file-backed lifecycles in one process. Post-teardown virtual size stayed constant. See [EMBED.md](EMBED.md) for timing, resident memory and the synchronization cost.

**Pinned guest.** [Linux 7.4.0-wisp](KERNEL.md#verification-on-apple-silicon) keeps 4 KiB pages and enables large file-cache folios. The stock guest passed 20 four-vCPU boots, startup rollback, shutdown with disk I/O in flight, disk restart and VirtioFS.

**Earlier guest.** Linux 6.12.121-wisp and its expanded configuration matched their SHA-256 locks across independent compilations. The kernel passed one through four vCPUs, live I/O shutdown, rollback, disk restart, VirtioFS and a 100-boot stress run. With four CPUs and 256 MiB the median creation-to-teardown time was 17 ms across 20 boots. Wick passed the live Alpine pull, warm repeat and guest-loss replacement checks on this kernel.

**Done when** a standalone caller boots Linux without Wick on one and multiple vCPUs, persists disk writes across restart, recovers from partial startup and shuts down with I/O pending. Verify resource release over repeated cycles.

## 3. Support everyday Docker workflows (verified)

**Verified in the bounded probe.** Docker CLI 29.10.2 controlled a [detached Alpine service](DETACHED.md) on Linux 6.12.121-wisp. It stayed alive beyond the foreground deadline, appeared in `ps` and `inspect`, logged to both streams and exited zero on graceful stop. A concurrent waiter received its exit status. Removal freed the name for a second process, which exited 137 on kill.

**Networking verified in the probe.** [Opt-in IPv4 networking](NETWORK.md) passed DNS resolution, outbound HTTP and a second run with no network route. Two detached Alpine services returned different HTTP responses on the same published loopback TCP port. Docker reported the mapping and an occupied listener failed cleanly before a successful retry.

**Exec verified in the probe.** [Non-interactive exec](DETACHED.md#running-commands-inside-a-service) shares the service's namespaces and root mount policy. The stock CLI passed environment and working directory overrides, independent stdout, stderr and status, client loss and stop during an active command. An exec child reached the published service through guest loopback.

**Storage verified in the probe.** A detached writer saved data through exec on a [named volume](VOLUMES.md). After a clean Wick restart, two successive Alpine services served the saved bytes on the same localhost port. The CLI verified read-only mounts, inspection, in-use protection and deletion across restarts.

**Root mount policy.** [Read-only image roots](DETACHED.md#read-only-roots-and-private-temporary-files)
apply to launch and exec. The stock CLI supports an independent writable
mount and private scratch storage with `--tmpfs /tmp`.

**Resource limits verified in the probe.** [Cgroup v2 budgets](DETACHED.md#resource-limits) apply to foreground runs, detached services and exec children. The stock CLI verified CPU throttling, memory exhaustion, PID rejection and reuse after a failed launch. Two resource-limited Alpine services read the saved volume over HTTP after Wick restarted.

**Image process restrictions verified in the probe.** The [fixed ARM64 policy](DETACHED.md#image-process-policy) covers foreground commands, detached services and exec children. The offline fixture checked identity, all five capability sets, no new privileges, seccomp mode and syscall results after exec. Alpine passed the exec and persistent HTTP service workflows.

**Sustained sessions verified.** [Serve mode](DETACHED.md#sustained-sessions) passed 21 mixed Alpine starts in one VM and over 255 execs on one offline service. In the [long volume check](VOLUMES.md), a resource-limited Alpine service returned persisted data after 125 seconds. Eleven replacements reused the same loopback port and volume. The CLI verified logs, inspection, guest loopback access via exec, stop and removal. Shutdown released the disk for a fresh Wick process. Separate tests covered idle shutdown, interrupted requests and termination during exec.

**Remaining scope.** The networked `serve` session supports one active container and one IPv4 loopback TCP mapping. Richer logs, interactive exec and more signals remain open. Review user and cgroup namespace isolation before using untrusted workloads.

**Done when** a stock CLI can start a detached service, reach it on a published localhost port, inspect it, read logs, execute a command, stop and remove it. Recreate it with the same volume and verify the data survived. Check resource limits and cleanup after a Wick restart.

## 4. Make shared projects correct and fast (verified for the probe)

```sh
docker run --rm -v "$PWD:/workspace" -w /workspace alpine ls
```

**Verified in the [project probe](PROJECTS.md).** Stock Docker CLI runs Alpine with an explicitly authorized read-only or writable bind. Host and guest changes, concurrent replacement, denied writes and path confinement passed. The 64-input synthetic incremental check matched clean output. Median exec latency was 25.37 ms on the bind and 15.44 ms on guest-local storage.

**Developer workloads verified.** [Git status and incremental C builds](PROJECTS.md#git-status-and-incremental-c-builds) matched native Git and clean ARM64 builds. In 20 warm rounds, clean status took 62.71 ms median on the bind and 15.68 ms locally. A guest-private index reduced the bind median to 41.05 ms in the probe. Rebuilding one changed translation unit took 20.52 ms on the bind and 18.79 ms locally.

**Remaining scope.** Git metadata overhead is still significant. The private index is a benchmark experiment. Keep outputs guest-local and preserve host edit visibility. Writable binds support directory creation and removal. Link semantics, multiple simultaneous mounts and broader toolchains remain open.

**Done when** both sides observe creates, same-size edits, atomic replacements, renames and deletions without editor cooperation. Test symlink escapes, denied writes and concurrent changes. Verify Git status and incremental build output against clean references. Measure latency against guest-local storage before adopting caching or synchronization changes.

## 5. Docker performance parity (in progress)

Run the [full Docker matrix](BENCHMARKS.md#docker-performance-parity)
for performance comparisons. The [December 18 rerun](BENCHMARKS.md#full-comparison-after-density-and-stream-optimizations)
covered all 17 workloads. Wick led 12 of 15 shared medians and 9 slow
tails. Excluding both unusually slow Kiri network results leaves 10 of
13 medians and 7 slow tails. That run lacked a BuildKit builder and stock nginx
could not write its cache directory. [Stats sampling](BENCHMARKS.md#density-after-reducing-stats-latency)
brought the density workload to 42 containers/s versus 21 on Kiri.
**Live bind reads without writer cooperation.** Serial `project-rw` and
`project-ro` now default to the [balanced cache](BENCHMARKS.md#writable-bind-default)
with the paired kernel. The stock guest remains a direct control. Target
15,000 MiB/s warm and track refill tails and aggregate throughput separately.
Keep testing ordered ordinary writes, restored timestamps, held descriptors,
truncation, replacement, watcher loss and grant changes. Before extending
this to concurrent grants, stress writes during fills and isolate readers
across separate grant lifetimes. Keep pooled sessions direct.
Allow delayed bulk visibility only for stores through an already-dirty host
mapping. Retain the one-second cache lifetime without renewal on hits.
Record the immediate result and require fresh data at the 1.1 s recheck.
Prefer immediate mapped visibility if it costs only a few percent of warm
throughput. Compare against the same mode and check refill tails too.
Cooperative publication and immutable snapshots are separate modes.

The [capacity check](BENCHMARKS.md#thousand-container-capacity) verified
1,000 idle Alpine containers sharing one image with two vCPUs and 8 GiB.
Wick checks guest memory and descriptor budgets at startup. Full-ID requests
use a verified routing hint. Publication and reader dispatch visit touched
records. Creation, name and prefix lookup still scan the pool. Measure these
paths under churn, mixed images, concurrent starts, exits and log traffic
before increasing the default. Evaluate active resource usage separately
from idle capacity.
The [attach benchmark](BENCHMARKS.md#arm64-attach-throughput) shows
higher bulk throughput in both directions. Investigate the repeatable
concurrent dd plus wc slowdown on two vCPUs before widening the window.
The [Lua probe](BENCHMARKS.md#developer-workloads-after-snapshot-discovery)
measured 23 ms per verified save and rebuild with a running tmpfs
replica, but 659 ms to install and build on first use. Profile initial
replica population and repeated small-file opens before tuning more
sequential transfers.

The two-vCPU, 8 GiB profile verified [warm pull revalidation](BENCHMARKS.md#warm-pull-request-buffering) and brought
volume reads close to Kiri. The [attached lifecycle](BENCHMARKS.md#attached-lifecycle)
now uses pidfd readiness. Keep the native Wick client and stock Docker
measurements separate. [Bounded metadata parsing](BENCHMARKS.md#warm-create-optimization)
reduced attached create to 0.28 ms. The [full rerun](BENCHMARKS.md#full-rerun-after-warm-create-optimization)
showed large gaps in bind reads and exec start. [Larger direct reads](BENCHMARKS.md#direct-bind-reads)
more than doubled two-vCPU throughput. [Bounded peer waits](BENCHMARKS.md#peer-parking-and-guest-cache-trials)
added 8% in paired runs. A [persistent guest mount](BENCHMARKS.md#persistent-mount-results)
now supports reuse between containers in a read-only benchmark with
host invalidation on reopen. Keep direct reads for live binds requiring
immediate visibility. [Mount-specific readahead](BENCHMARKS.md#first-buffered-read)
reduced the initial fill to about 2,048 requests per GiB. [First-touch controls](BENCHMARKS.md#first-touch-controls)
favor sparse startup. Host preparation improved first reads but added more
startup time and memory. [First launch and first transfer](BENCHMARKS.md#first-launch-and-first-transfer)
found about 100 ms of first-command overhead even without reading the
file. [Faster image preparation](BENCHMARKS.md#cold-image-preparation)
cut first launch to 59–67 ms with system zlib and guest ARM SHA-256.
Bind setup was under half a millisecond. The [first transfer breakdown](BENCHMARKS.md#first-transfer-breakdown)
points to reply publication and time inside HVF between reads. The
[guest copy control](BENCHMARKS.md#guest-copy-control) saved 62 ms per
GiB with sendfile to /dev/null on cached mounts. [Direct placement](BENCHMARKS.md#direct-placement-into-guest-pages)
now defaults on for eligible live project reads. The [guarded rerun](BENCHMARKS.md#guarded-live-reads)
verified sibling inline exec progress under injected storage delay.
The [live transfer matrix](BENCHMARKS.md#live-read-transfer-matrix)
identifies larger requests as the main single-reader win and deeper
queues as useful for concurrent readers. Keep both opt-in pending
mixed small-file, memory and tail-latency checks. The [live guest probe](BENCHMARKS.md#live-guest-reads-and-interrupt-delivery)
found that aligned direct reads already target application pages.
Host service alone consumes about 66 of the 68 ms/GiB budget for
15,000 MiB/s. The [smaller read sweep](BENCHMARKS.md#smaller-direct-reads-and-guest-concurrency)
verified overlap with two threads in one process. Smaller direct
placements regressed several sizes. Keep them opt-in. The [paired guest](BENCHMARKS.md#paired-direct-reads)
overlapped page preparation and release within a blocking read.
It showed no consistent win and cannot accelerate a syscall that fits
one request. Retain stock Linux. The [parallel host trial](BENCHMARKS.md#parallel-host-reads)
improved median single-reader throughput by 4.1% at 16.4% more
VM CPU time. Keep single-call preadv for live binds. Two separate
reads can observe different versions under concurrent writes.
The [mapped host probe](BENCHMARKS.md#mapped-host-copies) found that Mach
copies can succeed past EOF and cost more than preadv with scratch.
Reserve raw mapped copy experiments for immutable inputs.
Require live edit visibility on every candidate.
The [held descriptor experiment](BENCHMARKS.md#held-descriptor-invalidation)
caught restored-mtime edits with a separate ctime-aware kernel but
revalidating on every read cost nearly half the warm throughput.
The [shared generation probe](BENCHMARKS.md#shared-read-validation)
reached Kiri-class warm throughput on read-only inputs. Stock live binds stay
direct. [Ordered host edits](BENCHMARKS.md#ordered-host-edits) exposed
stale bytes inside the 1 ms interval and on mapped pages. The poll
completion check passed the stalled-watcher probe at higher CPU cost.
Before expanding it, test racing fills and grant revocation, establish
event ordering and measure contention between two filesystem clients.
The experimental guest rejects buffered mmap. [Demand validation](BENCHMARKS.md#demand-driven-validation)
removed the polling thread and nearly halved CPU cost versus the fence.
Host mapped writes stayed stale even with per-read GETATTR. The [balanced policy](BENCHMARKS.md#balanced-read-only-binds) now runs by
default for serial live projects with the paired generation kernel.
Warm throughput approached Kiri. [Staggered expiry](BENCHMARKS.md#read-only-refill-latency)
reduced the longest stalls but lowered sustained throughput. Keep one
deadline per inode. [Scoped invalidation](BENCHMARKS.md#unrelated-bind-edits) now
avoids most refills of unchanged files when another watched file changes.
The [refill breakdown](BENCHMARKS.md#writable-bind-refill-breakdown)
puts over 90% of the expired read after the first MiB. Prioritize avoiding
full transfers on unchanged files while preserving silent edit detection. Test
concurrent writers and readers before extending the policy.

Use [synchronous adaptive verification](NOTES.md#balanced-live-binds)
with four-way `pread` by default on eligible balanced reads. Preserve the
one-second deadline for silent mapped edits. The [mapped comparison](BENCHMARKS.md#comparing-against-a-live-mac-mapping)
added process-wide fault handling and showed no consistent launch throughput
gain. Keep whole-inode invalidation for generation changes, misses and
ineligible files. Preserve the [host edit visibility checks](BENCHMARKS.md#host-edit-visibility-during-bind-reads)
when evaluating future changes.

Keep direct reads as the correctness control for arbitrary host writers.
The [cooperative generation cache](BENCHMARKS.md#cooperative-generation-cache)
passed ordered mapped writes with an explicit host publication barrier.
Before adapting it to managed workspaces, enforce exclusive publication,
stress concurrent fills and grant changes, and measure unrelated-file
refills from export-wide invalidation.
[Read-only APFS snapshots](BENCHMARKS.md#read-only-project-snapshots)
verified stable inputs across launches with the stock guest and no
watcher. [Rolling read-ahead](BENCHMARKS.md#snapshot-read-ahead)
reduced median first-read time from 350 to 301 ms per GiB. Capturing
4043 entries cost 360–368 ms. [Managed publication](BENCHMARKS.md#managed-snapshot-publication)
reused a fixed tree across fresh VMs in a median 0.151 ms unchanged
and 0.352 ms for one mapped edit. Keep snapshots opt-in. [Workspace batch recovery](BENCHMARKS.md#workspace-batch-recovery)
recaptures on missing history and layout changes. [Snapshot discovery](BENCHMARKS.md#snapshot-change-discovery)
allows a quiescent source without a writer-supplied batch. It walks
every entry. Keep the declared batch path for cooperating writers.
Before product use establish how to pause edits during capture or
obtain a consistent source view.
Guest pages remain private to each VM.
The [six-image check](DETACHED.md#docker-hub-image-compatibility) passed
on the streaming pool. The full matrix now includes the pooled stream,
concurrency and stats rows. Keep the stock nginx failure visible until
its default paths work under the container user policy. Track BuildKit
and PostgreSQL initialization separately.

**Exit criteria.** Reproduce all 17 workloads on both engines, report
median and slow tail with matching resources and cache conditions, and
match or beat Kiri on most workloads. Keep failures visible and verify
that optimizations preserve isolation, output, exit codes and durability.

## 6. Validate a developer stack and compare performance

Run a pinned [Wick Compose](COMPOSE.md) project with two services, service discovery, a published port, a source mount and persistent data. Verify `wick compose up`, edits, restart and `wick compose down`. Use Docker Compose as the reference. Track buildx separately when a selected workflow needs it.

**Concurrent lifecycles verified in the [pair probe](DETACHED.md#two-detached-services).** Both services have independent image roots, cgroups, execs, logs and exit codes. A live project bind remained available while the other service was replaced. The opt-in [wick network](NETWORK.md#private-pair-network) carried HTTP in both directions on the same port. DNS followed slot replacement and an isolated container could not connect. The [integrated pair check](VOLUMES.md#two-service-check) published a frontend on loopback and relayed HTTP to a private backend by name. The backend reopened its saved data read-only after replacement. Both slot orders worked. Shutdown released the listener and volume disk. The [first comparison](BENCHMARKS.md) covers warm lifecycle, exec, concurrent creation and small-file access.

**Comparison method.** Use the [pinned kiri-bench revision](https://github.com/libracoder/kiri-bench/tree/a4e471cfe584f8aaaf5ba0166d7a00c21835a12a) and run one engine at a time on the same Mac. Follow [Kiri’s four-engine methodology](https://docs.runkiri.com/benchmarks/) with the same Docker CLI, warm images, two CPUs and 8 GB per engine where supported. Use three warmups, 30 latency samples and five I/O samples. Keep raw results and report CLI timings separately from direct Engine API timings. Measure cold boot to agent readiness and uncached pulls separately.

Keep measuring the existing warm Alpine service when a sibling starts. Extend coverage to named volumes and large live mounts. Supplement sequential I/O with the same project tree for Git status, file walks and one-file rebuilds. Record unsupported cases explicitly.

**Done when** the stack passes end to end and a reproducible comparison against Kiri and Colima covers cold boot, warm start, pull and extraction, idle CPU and memory, Git, incremental builds, networking and concurrent jobs. Match hardware, VM resources, image digests and cache states. Report medians, tail latency, failures and configuration differences. The goal is to match or beat Kiri on most agreed workloads. Report wins and regressions explicitly.

## Keeping the plan focused

Collect baseline timings as each workflow becomes runnable. A benchmark finding becomes implementation work when it blocks correctness or explains a measured product gap. Keep experiments and raw results separate from this roadmap. Close milestones with evidence from the named workflows and record any remaining limitations.
