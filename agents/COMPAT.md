# Wick compatibility

Start with the command or field your project uses. A parser match means Wick
accepts at least one form. Values, combinations and runtime behavior can still differ.

README percentages count leaf commands with handlers and accepted flags per leaf,
including inherited flags even on unsupported commands. Global rows and command
groups are excluded. Docker build flags count when accepted by the Buildx build parser.
Compose YAML counts each named property at its schema definition, including nested keys.
Bake counts target attributes only. Ignored keys receive no credit.

Docker start --checkpoint and --checkpoint-dir are CLI forwarding only.
The managed engine rejects restoration.
See [checkpoint start](CLI.md#docker-checkpoint-start).

## Deliberately unsupported features

Wick targets local Linux containers in a managed VM on Apple Silicon Macs.
Entries marked **excluded** remain in the totals and receive no credit.
Skip them when choosing compatibility work. Other gaps have no implied delivery date.

- Swarm cluster management is outside the local runtime. Local Compose secrets and configs are separate.
- Native Compose rejects `deploy`. Set `scale`, `mem_limit`, `cpus` and `pids_limit` directly on services.
- Docker Model Runner is outside Wick’s scope, including `docker model`,
  `compose config --models` and Compose project and service `models` declarations.
- Windows CPU and I/O controls and Windows credential specs do not apply to Linux containers.
- Wick manages the container runtime and offers no GPU passthrough or physical disk controls.
  Compose blkio_config is excluded as a whole for now. Guest resource limits remain relevant.

Mac bind mounts do not promise Linux mount propagation or SELinux relabeling.
These are limits on specific options within otherwise supported mounts.

## Compose projects

Check the file limits first if a service fails during configuration.
Inspection commands can skip service settings they don’t need.

<details>
<summary>Compose file limits</summary>

These classifications apply to configuration and launch. Partial means
Wick handles some forms. The list of restrictions is not exhaustive.

- `attach` — Foreground up log selection. Explicit --attach overrides the service default and --no-attach wins.
- `cap_add` — Only NET_ADMIN, NET_BIND_SERVICE, SYS_NICE and SYS_TIME.
- `cap_drop` — Only ALL.
- `cgroup_parent` — Managed pool cgroupfs paths, up to 96 bytes and four components.
- `depends_on` — Optional dependencies and restart propagation are unsupported.
- `image` — Config digest resolution uses Docker Hub or GitLab.com service images.
- `network_mode` — Only host and none.
- `stdin_open` — Compose run overrides this field with --interactive and supports CLI terminal allocation. Live pipe stdin cannot be attached.
- `tmpfs` — Only /tmp without options, limited to 16 MiB per container.
- `tty` — Managed service terminals without restart policies. Compose run supports CLI terminal allocation.
- `user` — Explicit UID zero is rejected.
- `volumes` — Up to eight mounts per container.

**Unsupported project fields**

`configs`, `jobs`

**Ignored project fields**

`version`

**Project fields outside Wick’s scope**

`models`

**Service fields outside Wick’s scope**

`blkio_config`, `cpu_count`, `cpu_percent`, `credential_spec`, `deploy`, `gpus`, `models`, `runtime`

**Unsupported service fields**

`annotations`, `cgroup`, `configs`, `cpu_period`, `cpu_quota`, `cpu_rt_period`, `cpu_rt_runtime`, `cpu_shares`, `cpuset`, `device_cgroup_rules`, `devices`, `dns`, `dns_opt`, `dns_search`, `domainname`, `external_links`, `group_add`, `init`, `ipc`, `isolation`, `links`, `logging`, `mac_address`, `mem_reservation`, `mem_swappiness`, `memswap_limit`, `oom_kill_disable`, `oom_score_adj`, `post_start`, `pre_start`, `pre_stop`, `privileged`, `provider`, `pull_refresh_after`, `security_opt`, `shm_size`, `storage_opt`, `sysctls`, `ulimits`, `umask`, `use_api_socket`, `userns_mode`, `uts`, `volumes_from`

**Partially supported service fields**

`attach`, `build`, `cap_add`, `cap_drop`, `cgroup_parent`, `command`, `container_name`, `cpus`, `depends_on`, `develop`, `entrypoint`, `env_file`, `environment`, `expose`, `extends`, `extra_hosts`, `healthcheck`, `hostname`, `image`, `label_file`, `labels`, `mem_limit`, `network_mode`, `networks`, `pid`, `pids_limit`, `platform`, `ports`, `profiles`, `pull_policy`, `read_only`, `restart`, `scale`, `secrets`, `stdin_open`, `stop_grace_period`, `stop_signal`, `tmpfs`, `tty`, `user`, `volumes`, `working_dir`

</details>

<details>
<summary>Nested Compose keys (schema paths)</summary>

**Partial support**

`container_spec.networks.aliases`, `container_spec.networks.ipv4_address`, `container_spec.volumes.bind`, `container_spec.volumes.bind.create_host_path`, `container_spec.volumes.read_only`, `container_spec.volumes.source`, `container_spec.volumes.target`, `container_spec.volumes.type`, `container_spec.volumes.volume`, `container_spec.volumes.volume.nocopy`, `development.watch`, `development.watch.action`, `development.watch.exec`, `development.watch.ignore`, `development.watch.include`, `development.watch.initial_sync`, `development.watch.path`, `development.watch.target`, `env_file.path`, `env_file.required`, `healthcheck.disable`, `healthcheck.interval`, `healthcheck.retries`, `healthcheck.start_interval`, `healthcheck.start_period`, `healthcheck.test`, `healthcheck.timeout`, `include.path`, `network.driver`, `network.external`, `network.ipam`, `network.ipam.config`, `network.ipam.config.gateway`, `network.ipam.config.subnet`, `network.ipam.driver`, `network.name`, `secret.environment`, `secret.file`, `secret.name`, `service.extends.file`, `service.extends.service`, `service_config_or_secret.gid`, `service_config_or_secret.mode`, `service_config_or_secret.source`, `service_config_or_secret.target`, `service_config_or_secret.uid`, `workload_spec.build.additional_contexts`, `workload_spec.build.args`, `workload_spec.build.context`, `workload_spec.build.dockerfile`, `workload_spec.build.dockerfile_inline`, `workload_spec.build.labels`, `workload_spec.build.network`, `workload_spec.build.no_cache`, `workload_spec.build.platforms`, `workload_spec.build.provenance`, `workload_spec.build.pull`, `workload_spec.build.sbom`, `workload_spec.build.secrets`, `workload_spec.build.ssh`, `workload_spec.build.tags`, `workload_spec.build.target`, `workload_spec.depends_on.condition`, `workload_spec.ports.host_ip`, `workload_spec.ports.protocol`, `workload_spec.ports.published`, `workload_spec.ports.target`

**Outside Wick’s scope**

`container_spec.models.endpoint_var`, `container_spec.models.model_var`, `deployment.endpoint_mode`, `deployment.labels`, `deployment.mode`, `deployment.placement`, `deployment.placement.constraints`, `deployment.placement.max_replicas_per_node`, `deployment.placement.preferences`, `deployment.placement.preferences.spread`, `deployment.replicas`, `deployment.resources`, `deployment.resources.limits`, `deployment.resources.limits.cpus`, `deployment.resources.limits.memory`, `deployment.resources.limits.pids`, `deployment.resources.reservations`, `deployment.resources.reservations.cpus`, `deployment.resources.reservations.devices`, `deployment.resources.reservations.generic_resources`, `deployment.resources.reservations.memory`, `deployment.restart_policy`, `deployment.restart_policy.condition`, `deployment.restart_policy.delay`, `deployment.restart_policy.max_attempts`, `deployment.restart_policy.window`, `deployment.rollback_config`, `deployment.rollback_config.delay`, `deployment.rollback_config.failure_action`, `deployment.rollback_config.max_failure_ratio`, `deployment.rollback_config.monitor`, `deployment.rollback_config.order`, `deployment.rollback_config.parallelism`, `deployment.update_config`, `deployment.update_config.delay`, `deployment.update_config.failure_action`, `deployment.update_config.max_failure_ratio`, `deployment.update_config.monitor`, `deployment.update_config.order`, `deployment.update_config.parallelism`, `model.context_size`, `model.model`, `model.name`, `model.runtime_flags`

**Unclassified**

`blkio_limit.path`, `blkio_limit.rate`, `blkio_weight.path`, `blkio_weight.weight`, `config.content`, `config.environment`, `config.external`, `config.external.name`, `config.file`, `config.labels`, `config.name`, `config.template_driver`, `container_spec.blkio_config.device_read_bps`, `container_spec.blkio_config.device_read_iops`, `container_spec.blkio_config.device_write_bps`, `container_spec.blkio_config.device_write_iops`, `container_spec.blkio_config.weight`, `container_spec.blkio_config.weight_device`, `container_spec.credential_spec.config`, `container_spec.credential_spec.file`, `container_spec.credential_spec.registry`, `container_spec.devices.permissions`, `container_spec.devices.source`, `container_spec.devices.target`, `container_spec.logging.driver`, `container_spec.logging.options`, `container_spec.networks.driver_opts`, `container_spec.networks.gw_priority`, `container_spec.networks.interface_name`, `container_spec.networks.ipv6_address`, `container_spec.networks.link_local_ips`, `container_spec.networks.mac_address`, `container_spec.networks.priority`, `container_spec.networks.use_service_name_alias`, `container_spec.volumes.bind.propagation`, `container_spec.volumes.bind.recursive`, `container_spec.volumes.bind.selinux`, `container_spec.volumes.consistency`, `container_spec.volumes.image`, `container_spec.volumes.image.subpath`, `container_spec.volumes.tmpfs`, `container_spec.volumes.tmpfs.mode`, `container_spec.volumes.tmpfs.size`, `container_spec.volumes.volume.labels`, `container_spec.volumes.volume.subpath`, `devices.capabilities`, `devices.count`, `devices.device_ids`, `devices.driver`, `devices.options`, `env_file.format`, `generic_resources.discrete_resource_spec`, `generic_resources.discrete_resource_spec.kind`, `generic_resources.discrete_resource_spec.value`, `gpus.capabilities`, `gpus.count`, `gpus.device_ids`, `gpus.driver`, `gpus.options`, `include.env_file`, `include.project_directory`, `job.extends`, `job.extends.file`, `job.extends.service`, `job.profiles`, `job.triggers`, `job.triggers.manual`, `job.triggers.schedule`, `network.attachable`, `network.driver_opts`, `network.enable_ipv4`, `network.enable_ipv6`, `network.external.name`, `network.internal`, `network.ipam.config.aux_addresses`, `network.ipam.config.ip_range`, `network.ipam.options`, `network.labels`, `pre_start_hook.per_replica`, `schedule.concurrency`, `schedule.cron`, `schedule.missed_fires`, `schedule.timezone`, `secret.driver`, `secret.driver_opts`, `secret.external`, `secret.external.name`, `secret.labels`, `secret.template_driver`, `service.provider.options`, `service.provider.type`, `service_hook.command`, `service_hook.environment`, `service_hook.privileged`, `service_hook.user`, `service_hook.working_dir`, `ulimits.hard`, `ulimits.soft`, `volume.driver`, `volume.driver_opts`, `volume.external`, `volume.external.name`, `volume.labels`, `volume.name`, `workload_spec.build.cache_from`, `workload_spec.build.cache_to`, `workload_spec.build.entitlements`, `workload_spec.build.extra_hosts`, `workload_spec.build.isolation`, `workload_spec.build.no_cache_filter`, `workload_spec.build.privileged`, `workload_spec.build.shm_size`, `workload_spec.build.ulimits`, `workload_spec.depends_on.required`, `workload_spec.depends_on.restart`, `workload_spec.ports.app_protocol`, `workload_spec.ports.mode`, `workload_spec.ports.name`

</details>

## Command reference

Counts include inherited options in each command scope.
Aliases and Wick extensions are excluded. A group can have working subcommands
even when the group itself has no direct handler.

<details>
<summary>Missing compose up flags</summary>

None

</details>

<details>
<summary>Compose 5.8.1 commands and flags</summary>

<details>
<summary>Global flags — 7 of 16 flags accepted</summary>

**Accepted**

`--dry-run`, `--env-file`, `--file`, `--parallel`, `--profile`, `--progress`, `--project-name`

**Unsupported**

`--all-resources`, `--ansi`, `--compatibility`, `--insecure-registry`, `--no-ansi`, `--project-directory`, `--verbose`, `--version`, `--workdir`

</details>

<details>
<summary>attach — 5 of 5 flags accepted</summary>

**Accepted**

`--detach-keys`, `--dry-run`, `--index`, `--no-stdin`, `--sig-proxy`

**Unsupported**

None

</details>

<details>
<summary>build — 19 of 19 flags accepted</summary>

**Accepted**

`--build-arg`, `--builder`, `--check`, `--compress`, `--dry-run`, `--force-rm`, `--memory`, `--no-cache`, `--no-rm`, `--parallel`, `--print`, `--progress`, `--provenance`, `--pull`, `--push`, `--quiet`, `--sbom`, `--ssh`, `--with-dependencies`

**Unsupported**

None

</details>

<details>
<summary>config — 19 of 20 flags accepted</summary>

**Accepted**

`--dry-run`, `--environment`, `--format`, `--hash`, `--images`, `--lock-image-digests`, `--networks`, `--no-consistency`, `--no-env-resolution`, `--no-interpolate`, `--no-normalize`, `--no-path-resolution`, `--output`, `--profiles`, `--quiet`, `--resolve-image-digests`, `--services`, `--variables`, `--volumes`

- `--no-normalize`: Variable inventory mode only.
- `--resolve-image-digests`: Variable inventory mode only; no registry requests.

**Unsupported**

None

**Outside Wick’s scope**

`--models`

</details>

<details>
<summary>down — 5 of 5 flags accepted</summary>

**Accepted**

`--dry-run`, `--remove-orphans`, `--rmi`, `--timeout`, `--volumes`

**Unsupported**

None

</details>

<details>
<summary>exec — 10 of 10 flags accepted</summary>

**Accepted**

`--detach`, `--dry-run`, `--env`, `--index`, `--interactive`, `--no-tty`, `--privileged`, `--tty`, `--user`, `--workdir`

**Unsupported**

None

</details>

<details>
<summary>logs — 9 of 9 flags accepted</summary>

**Accepted**

`--dry-run`, `--follow`, `--index`, `--no-color`, `--no-log-prefix`, `--since`, `--tail`, `--timestamps`, `--until`

**Unsupported**

None

</details>

<details>
<summary>ps — 9 of 9 flags accepted</summary>

**Accepted**

`--all`, `--dry-run`, `--filter`, `--format`, `--no-trunc`, `--orphans`, `--quiet`, `--services`, `--status`

**Unsupported**

None

</details>

<details>
<summary>pull — 8 of 8 flags accepted</summary>

**Accepted**

`--dry-run`, `--ignore-buildable`, `--ignore-pull-failures`, `--include-deps`, `--no-parallel`, `--parallel`, `--policy`, `--quiet`

**Unsupported**

None

</details>

<details>
<summary>restart — 3 of 3 flags accepted</summary>

**Accepted**

`--dry-run`, `--no-deps`, `--timeout`

**Unsupported**

None

</details>

<details>
<summary>run — 27 of 27 flags accepted</summary>

**Accepted**

`--build`, `--cap-add`, `--cap-drop`, `--detach`, `--dry-run`, `--entrypoint`, `--env`, `--env-from-file`, `--interactive`, `--label`, `--name`, `--no-deps`, `--no-recreate`, `--no-tty`, `--publish`, `--pull`, `--quiet`, `--quiet-build`, `--quiet-pull`, `--remove-orphans`, `--rm`, `--service-ports`, `--tty`, `--use-aliases`, `--user`, `--volume`, `--workdir`

**Unsupported**

None

</details>

<details>
<summary>start — 3 of 3 flags accepted</summary>

**Accepted**

`--dry-run`, `--wait`, `--wait-timeout`

**Unsupported**

None

</details>

<details>
<summary>stop — 2 of 2 flags accepted</summary>

**Accepted**

`--dry-run`, `--timeout`

**Unsupported**

None

</details>

<details>
<summary>up — 30 of 30 flags accepted</summary>

**Accepted**

`--abort-on-container-exit`, `--abort-on-container-failure`, `--always-recreate-deps`, `--attach`, `--attach-dependencies`, `--build`, `--detach`, `--dry-run`, `--exit-code-from`, `--force-recreate`, `--menu`, `--no-attach`, `--no-build`, `--no-color`, `--no-deps`, `--no-log-prefix`, `--no-recreate`, `--no-start`, `--pull`, `--quiet-build`, `--quiet-pull`, `--remove-orphans`, `--renew-anon-volumes`, `--scale`, `--timeout`, `--timestamps`, `--wait`, `--wait-timeout`, `--watch`, `--yes`

**Unsupported**

None

</details>

<details>
<summary>version — 3 of 3 flags accepted</summary>

**Accepted**

`--dry-run`, `--format`, `--short`

**Unsupported**

None

</details>

<details>
<summary>watch — 4 of 4 flags accepted</summary>

**Accepted**

`--dry-run`, `--no-up`, `--prune`, `--quiet`

**Unsupported**

None

</details>


**No direct handler**

`alpha`, `alpha generate`, `alpha viz`, `bridge`, `bridge convert`, `bridge transformations`, `bridge transformations create`, `bridge transformations list`, `commit`, `cp`, `create`, `docker-cli-plugin-hooks`, `events`, `export`, `images`, `kill`, `ls`, `pause`, `port`, `publish`, `push`, `rm`, `scale`, `stats`, `top`, `unpause`, `volumes`, `wait`

</details>

<details>
<summary>Docker 29.10.2 commands and flags</summary>

<details>
<summary>Global flags — 0 of 12 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--cloud`, `--config`, `--context`, `--debug`, `--host`, `--log-level`, `--tls`, `--tlscacert`, `--tlscert`, `--tlskey`, `--tlsverify`, `--version`

</details>

<details>
<summary>attach — 3 of 3 flags accepted</summary>

**Accepted**

`--detach-keys`, `--no-stdin`, `--sig-proxy`

**Unsupported**

None

</details>

<details>
<summary>container attach — 3 of 3 flags accepted</summary>

**Accepted**

`--detach-keys`, `--no-stdin`, `--sig-proxy`

**Unsupported**

None

</details>

<details>
<summary>container cp — 3 of 3 flags accepted</summary>

**Accepted**

`--archive`, `--follow-link`, `--quiet`

**Unsupported**

None

</details>

<details>
<summary>container create — 39 of 104 flags accepted</summary>

**Accepted**

`--add-host`, `--annotation`, `--attach`, `--blkio-weight`, `--cap-add`, `--cap-drop`, `--cgroup-parent`, `--cpus`, `--entrypoint`, `--env`, `--env-file`, `--hostname`, `--interactive`, `--ip`, `--label`, `--label-file`, `--memory`, `--mount`, `--name`, `--net`, `--net-alias`, `--network`, `--network-alias`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--rm`, `--stop-signal`, `--tmpfs`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--cgroupns`, `--cidfile`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--device`, `--device-cgroup-rule`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--expose`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--security-opt`, `--shm-size`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

**Outside Wick’s scope**

`--blkio-weight-device`, `--cpu-count`, `--cpu-percent`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--gpus`, `--io-maxbandwidth`, `--io-maxiops`, `--runtime`

</details>

- container diff — no local flags
<details>
<summary>container exec — 9 of 9 flags accepted</summary>

**Accepted**

`--detach`, `--detach-keys`, `--env`, `--env-file`, `--interactive`, `--privileged`, `--tty`, `--user`, `--workdir`

**Unsupported**

None

</details>

<details>
<summary>container export — 1 of 1 flags accepted</summary>

**Accepted**

`--output`

**Unsupported**

None

</details>

<details>
<summary>container inspect — 2 of 2 flags accepted</summary>

**Accepted**

`--format`, `--size`

**Unsupported**

None

</details>

<details>
<summary>container kill — 1 of 1 flags accepted</summary>

**Accepted**

`--signal`

**Unsupported**

None

</details>

<details>
<summary>container logs — 6 of 6 flags accepted</summary>

**Accepted**

`--details`, `--follow`, `--since`, `--tail`, `--timestamps`, `--until`

**Unsupported**

None

</details>

<details>
<summary>container ls — 8 of 8 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--format`, `--last`, `--latest`, `--no-trunc`, `--quiet`, `--size`

**Unsupported**

None

</details>

- container pause — no local flags
- container port — no local flags
<details>
<summary>container prune — 2 of 2 flags accepted</summary>

**Accepted**

`--filter`, `--force`

**Unsupported**

None

</details>

- container rename — no local flags
<details>
<summary>container restart — 3 of 3 flags accepted</summary>

**Accepted**

`--signal`, `--time`, `--timeout`

**Unsupported**

None

</details>

<details>
<summary>container rm — 3 of 3 flags accepted</summary>

**Accepted**

`--force`, `--link`, `--volumes`

**Unsupported**

None

</details>

<details>
<summary>container run — 42 of 107 flags accepted</summary>

**Accepted**

`--add-host`, `--annotation`, `--attach`, `--cap-add`, `--cap-drop`, `--cgroup-parent`, `--cidfile`, `--cpus`, `--detach`, `--detach-keys`, `--entrypoint`, `--env`, `--env-file`, `--hostname`, `--interactive`, `--ip`, `--label`, `--label-file`, `--memory`, `--mount`, `--name`, `--net`, `--net-alias`, `--network`, `--network-alias`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--rm`, `--sig-proxy`, `--stop-signal`, `--tmpfs`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--blkio-weight`, `--cgroupns`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--device`, `--device-cgroup-rule`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--expose`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--security-opt`, `--shm-size`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

**Outside Wick’s scope**

`--blkio-weight-device`, `--cpu-count`, `--cpu-percent`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--gpus`, `--io-maxbandwidth`, `--io-maxiops`, `--runtime`

</details>

<details>
<summary>container start — 5 of 5 flags accepted</summary>

**Accepted**

`--attach`, `--checkpoint`, `--checkpoint-dir`, `--detach-keys`, `--interactive`

**Unsupported**

None

</details>

<details>
<summary>container stats — 4 of 4 flags accepted</summary>

**Accepted**

`--all`, `--format`, `--no-stream`, `--no-trunc`

**Unsupported**

None

</details>

<details>
<summary>container stop — 3 of 3 flags accepted</summary>

**Accepted**

`--signal`, `--time`, `--timeout`

**Unsupported**

None

</details>

- container top — no local flags
- container unpause — no local flags
- container wait — no local flags
- context — no local flags
<details>
<summary>context create — 3 of 3 flags accepted</summary>

**Accepted**

`--description`, `--docker`, `--from`

**Unsupported**

None

</details>

<details>
<summary>context inspect — 1 of 1 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

None

</details>

<details>
<summary>context ls — 2 of 2 flags accepted</summary>

**Accepted**

`--format`, `--quiet`

**Unsupported**

None

</details>

<details>
<summary>context rm — 1 of 1 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

None

</details>

- context show — no local flags
- context use — no local flags
<details>
<summary>cp — 3 of 3 flags accepted</summary>

**Accepted**

`--archive`, `--follow-link`, `--quiet`

**Unsupported**

None

</details>

<details>
<summary>create — 39 of 104 flags accepted</summary>

**Accepted**

`--add-host`, `--annotation`, `--attach`, `--blkio-weight`, `--cap-add`, `--cap-drop`, `--cgroup-parent`, `--cpus`, `--entrypoint`, `--env`, `--env-file`, `--hostname`, `--interactive`, `--ip`, `--label`, `--label-file`, `--memory`, `--mount`, `--name`, `--net`, `--net-alias`, `--network`, `--network-alias`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--rm`, `--stop-signal`, `--tmpfs`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--cgroupns`, `--cidfile`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--device`, `--device-cgroup-rule`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--expose`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--security-opt`, `--shm-size`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

**Outside Wick’s scope**

`--blkio-weight-device`, `--cpu-count`, `--cpu-percent`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--gpus`, `--io-maxbandwidth`, `--io-maxiops`, `--runtime`

</details>

- diff — no local flags
<details>
<summary>events — 1 of 4 flags accepted</summary>

**Accepted**

`--filter`

**Unsupported**

`--format`, `--since`, `--until`

</details>

<details>
<summary>exec — 9 of 9 flags accepted</summary>

**Accepted**

`--detach`, `--detach-keys`, `--env`, `--env-file`, `--interactive`, `--privileged`, `--tty`, `--user`, `--workdir`

**Unsupported**

None

</details>

<details>
<summary>export — 1 of 1 flags accepted</summary>

**Accepted**

`--output`

**Unsupported**

None

</details>

<details>
<summary>history — 3 of 5 flags accepted</summary>

**Accepted**

`--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--human`, `--platform`

</details>

<details>
<summary>image history — 3 of 5 flags accepted</summary>

**Accepted**

`--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--human`, `--platform`

</details>

<details>
<summary>image inspect — 1 of 2 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

`--platform`

</details>

<details>
<summary>image load — 2 of 3 flags accepted</summary>

**Accepted**

`--input`, `--quiet`

**Unsupported**

`--platform`

</details>

<details>
<summary>image ls — 6 of 7 flags accepted</summary>

**Accepted**

`--all`, `--digests`, `--filter`, `--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--tree`

</details>

<details>
<summary>image prune — 3 of 3 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--force`

**Unsupported**

None

</details>

<details>
<summary>image pull — 2 of 4 flags accepted</summary>

**Accepted**

`--platform`, `--quiet`

**Unsupported**

`--all-tags`, `--disable-content-trust`

</details>

<details>
<summary>image rm — 1 of 3 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

`--no-prune`, `--platform`

</details>

<details>
<summary>image save — 1 of 2 flags accepted</summary>

**Accepted**

`--output`

**Unsupported**

`--platform`

</details>

- image tag — no local flags
<details>
<summary>images — 6 of 7 flags accepted</summary>

**Accepted**

`--all`, `--digests`, `--filter`, `--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--tree`

</details>

<details>
<summary>info — 1 of 1 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

None

</details>

<details>
<summary>inspect — 2 of 3 flags accepted</summary>

**Accepted**

`--format`, `--type`

**Unsupported**

`--size`

</details>

<details>
<summary>kill — 1 of 1 flags accepted</summary>

**Accepted**

`--signal`

**Unsupported**

None

</details>

<details>
<summary>load — 2 of 3 flags accepted</summary>

**Accepted**

`--input`, `--quiet`

**Unsupported**

`--platform`

</details>

<details>
<summary>login — 3 of 3 flags accepted</summary>

**Accepted**

`--password`, `--password-stdin`, `--username`

**Unsupported**

None

</details>

- logout — no local flags
<details>
<summary>logs — 6 of 6 flags accepted</summary>

**Accepted**

`--details`, `--follow`, `--since`, `--tail`, `--timestamps`, `--until`

**Unsupported**

None

</details>

<details>
<summary>network create — 4 of 17 flags accepted</summary>

**Accepted**

`--driver`, `--gateway`, `--label`, `--subnet`

**Unsupported**

`--attachable`, `--aux-address`, `--config-from`, `--config-only`, `--ingress`, `--internal`, `--ip-range`, `--ipam-driver`, `--ipam-opt`, `--ipv4`, `--ipv6`, `--opt`, `--scope`

</details>

<details>
<summary>network inspect — 1 of 2 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

`--verbose`

</details>

<details>
<summary>network ls — 4 of 4 flags accepted</summary>

**Accepted**

`--filter`, `--format`, `--no-trunc`, `--quiet`

**Unsupported**

None

</details>

<details>
<summary>network prune — 2 of 2 flags accepted</summary>

**Accepted**

`--filter`, `--force`

**Unsupported**

None

</details>

<details>
<summary>network rm — 1 of 1 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

None

</details>

- pause — no local flags
- port — no local flags
<details>
<summary>ps — 8 of 8 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--format`, `--last`, `--latest`, `--no-trunc`, `--quiet`, `--size`

**Unsupported**

None

</details>

<details>
<summary>pull — 2 of 4 flags accepted</summary>

**Accepted**

`--platform`, `--quiet`

**Unsupported**

`--all-tags`, `--disable-content-trust`

</details>

- rename — no local flags
<details>
<summary>restart — 3 of 3 flags accepted</summary>

**Accepted**

`--signal`, `--time`, `--timeout`

**Unsupported**

None

</details>

<details>
<summary>rm — 3 of 3 flags accepted</summary>

**Accepted**

`--force`, `--link`, `--volumes`

**Unsupported**

None

</details>

<details>
<summary>rmi — 1 of 3 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

`--no-prune`, `--platform`

</details>

<details>
<summary>run — 42 of 107 flags accepted</summary>

**Accepted**

`--add-host`, `--annotation`, `--attach`, `--cap-add`, `--cap-drop`, `--cgroup-parent`, `--cidfile`, `--cpus`, `--detach`, `--detach-keys`, `--entrypoint`, `--env`, `--env-file`, `--hostname`, `--interactive`, `--ip`, `--label`, `--label-file`, `--memory`, `--mount`, `--name`, `--net`, `--net-alias`, `--network`, `--network-alias`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--rm`, `--sig-proxy`, `--stop-signal`, `--tmpfs`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--blkio-weight`, `--cgroupns`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--device`, `--device-cgroup-rule`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--expose`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--security-opt`, `--shm-size`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

**Outside Wick’s scope**

`--blkio-weight-device`, `--cpu-count`, `--cpu-percent`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--gpus`, `--io-maxbandwidth`, `--io-maxiops`, `--runtime`

</details>

<details>
<summary>save — 1 of 2 flags accepted</summary>

**Accepted**

`--output`

**Unsupported**

`--platform`

</details>

<details>
<summary>start — 5 of 5 flags accepted</summary>

**Accepted**

`--attach`, `--checkpoint`, `--checkpoint-dir`, `--detach-keys`, `--interactive`

**Unsupported**

None

</details>

<details>
<summary>stats — 4 of 4 flags accepted</summary>

**Accepted**

`--all`, `--format`, `--no-stream`, `--no-trunc`

**Unsupported**

None

</details>

<details>
<summary>stop — 3 of 3 flags accepted</summary>

**Accepted**

`--signal`, `--time`, `--timeout`

**Unsupported**

None

</details>

<details>
<summary>system df — 2 of 2 flags accepted</summary>

**Accepted**

`--format`, `--verbose`

**Unsupported**

None

</details>

<details>
<summary>system events — 1 of 4 flags accepted</summary>

**Accepted**

`--filter`

**Unsupported**

`--format`, `--since`, `--until`

</details>

<details>
<summary>system info — 1 of 1 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

None

</details>

<details>
<summary>system prune — 4 of 4 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--force`, `--volumes`

**Unsupported**

None

</details>

- tag — no local flags
- top — no local flags
- unpause — no local flags
<details>
<summary>version — 1 of 1 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

None

</details>

<details>
<summary>volume create — 2 of 14 flags accepted</summary>

**Accepted**

`--driver`, `--label`

**Unsupported**

`--availability`, `--group`, `--limit-bytes`, `--name`, `--opt`, `--required-bytes`, `--scope`, `--secret`, `--sharing`, `--topology-preferred`, `--topology-required`, `--type`

</details>

<details>
<summary>volume inspect — 1 of 1 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

None

</details>

<details>
<summary>volume ls — 3 of 4 flags accepted</summary>

**Accepted**

`--filter`, `--format`, `--quiet`

**Unsupported**

`--cluster`

</details>

<details>
<summary>volume prune — 3 of 3 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--force`

**Unsupported**

None

</details>

<details>
<summary>volume rm — 1 of 1 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

None

</details>

- wait — no local flags

**Outside Wick’s scope (Swarm)**

`config`, `config create`, `config inspect`, `config ls`, `config rm`, `node`, `node demote`, `node inspect`, `node ls`, `node promote`, `node ps`, `node rm`, `node update`, `secret`, `secret create`, `secret inspect`, `secret ls`, `secret rm`, `service`, `service create`, `service inspect`, `service logs`, `service ls`, `service ps`, `service rm`, `service rollback`, `service scale`, `service update`, `stack`, `stack config`, `stack deploy`, `stack ls`, `stack ps`, `stack rm`, `stack services`, `swarm`, `swarm ca`, `swarm init`, `swarm join`, `swarm join-token`, `swarm leave`, `swarm unlock`, `swarm unlock-key`, `swarm update`

**No direct handler**

`bake`, `builder`, `builder prune`, `checkpoint`, `checkpoint create`, `checkpoint ls`, `checkpoint rm`, `commit`, `container`, `container commit`, `container update`, `context export`, `context import`, `context update`, `image`, `image import`, `image push`, `import`, `manifest`, `manifest annotate`, `manifest create`, `manifest inspect`, `manifest push`, `manifest rm`, `network`, `network connect`, `network disconnect`, `plugin`, `plugin create`, `plugin disable`, `plugin enable`, `plugin inspect`, `plugin install`, `plugin ls`, `plugin push`, `plugin rm`, `plugin set`, `plugin upgrade`, `push`, `search`, `system`, `system dial-stdio`, `update`, `volume`, `volume update`

Delegated to Buildx — `build`, `builder build`, `image build`

</details>

<details>
<summary>Buildx 0.39.1 commands and flags</summary>

<details>
<summary>Global flags — 0 of 2 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--builder`, `--debug`

</details>

<details>
<summary>bake — 12 of 22 flags accepted</summary>

**Accepted**

`--builder`, `--file`, `--load`, `--metadata-file`, `--no-cache`, `--print`, `--progress`, `--provenance`, `--pull`, `--push`, `--sbom`, `--set`

**Unsupported**

`--allow`, `--call`, `--check`, `--debug`, `--jobs`, `--list`, `--list-targets`, `--list-variables`, `--policy`, `--var`

</details>

<details>
<summary>build — 25 of 51 flags accepted</summary>

**Accepted**

`--attest`, `--build-arg`, `--build-context`, `--builder`, `--cache-from`, `--cache-to`, `--cgroup-parent`, `--file`, `--label`, `--load`, `--metadata-file`, `--network`, `--no-cache`, `--output`, `--platform`, `--progress`, `--provenance`, `--pull`, `--push`, `--quiet`, `--sbom`, `--secret`, `--ssh`, `--tag`, `--target`

**Unsupported**

`--add-host`, `--allow`, `--annotation`, `--call`, `--check`, `--compress`, `--cpu-period`, `--cpu-quota`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--debug`, `--force-rm`, `--iidfile`, `--isolation`, `--memory`, `--memory-swap`, `--no-cache-filter`, `--policy`, `--print`, `--resource`, `--rm`, `--security-opt`, `--shm-size`, `--squash`, `--ulimit`

</details>

<details>
<summary>create — 4 of 15 flags accepted</summary>

**Accepted**

`--bootstrap`, `--driver`, `--name`, `--use`

**Unsupported**

`--append`, `--builder`, `--buildkitd-config`, `--buildkitd-flags`, `--config`, `--debug`, `--driver-opt`, `--leave`, `--node`, `--platform`, `--timeout`

</details>

<details>
<summary>imagetools create — 3 of 11 flags accepted</summary>

**Accepted**

`--annotation`, `--dry-run`, `--tag`

**Unsupported**

`--append`, `--builder`, `--debug`, `--file`, `--metadata-file`, `--platform`, `--prefer-index`, `--progress`

</details>

<details>
<summary>imagetools inspect — 2 of 4 flags accepted</summary>

**Accepted**

`--format`, `--raw`

**Unsupported**

`--builder`, `--debug`

</details>

<details>
<summary>inspect — 1 of 4 flags accepted</summary>

**Accepted**

`--bootstrap`

**Unsupported**

`--builder`, `--debug`, `--timeout`

</details>

<details>
<summary>ls — 0 of 5 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--builder`, `--debug`, `--format`, `--no-trunc`, `--timeout`

</details>

<details>
<summary>rm — 0 of 7 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--all-inactive`, `--builder`, `--debug`, `--force`, `--keep-daemon`, `--keep-state`, `--timeout`

</details>

<details>
<summary>use — 0 of 4 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--builder`, `--debug`, `--default`, `--global`

</details>

<details>
<summary>version — 0 of 2 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--builder`, `--debug`

</details>


**No direct handler**

`dap`, `dap attach`, `dap build`, `dial-stdio`, `du`, `history`, `history export`, `history import`, `history inspect`, `history inspect attachment`, `history logs`, `history ls`, `history open`, `history rm`, `history trace`, `imagetools`, `install`, `policy`, `policy eval`, `policy test`, `prune`, `replay`, `replay build`, `replay snapshot`, `replay verify`, `stop`, `uninstall`

</details>

<details>
<summary>Bake target attributes (HCL and JSON)</summary>

**Partially supported**

`args`, `attest`, `cache-from`, `cache-to`, `context`, `contexts`, `dockerfile`, `dockerfile-inline`, `inherits`, `labels`, `matrix`, `name`, `network`, `no-cache`, `output`, `platforms`, `pull`, `secret`, `ssh`, `tags`, `target`

**Unsupported**

`annotations`, `call`, `description`, `entitlements`, `extra-hosts`, `no-cache-filter`, `policy`, `resources`, `shm-size`, `ulimits`

</details>

## Engine API 1.52

Partial means a handler exists. Unclassified means we haven’t assessed the operation.
The [upstream inventory](../src/wick/compat/engine.json) includes request and response schemas.

<details>
<summary>Excluded operations (30)</summary>

| Request | Operation |
| --- | --- |
| `POST /configs/create` | ConfigCreate |
| `DELETE /configs/{id}` | ConfigDelete |
| `GET /configs/{id}` | ConfigInspect |
| `GET /configs` | ConfigList |
| `POST /configs/{id}/update` | ConfigUpdate |
| `DELETE /nodes/{id}` | NodeDelete |
| `GET /nodes/{id}` | NodeInspect |
| `GET /nodes` | NodeList |
| `POST /nodes/{id}/update` | NodeUpdate |
| `POST /secrets/create` | SecretCreate |
| `DELETE /secrets/{id}` | SecretDelete |
| `GET /secrets/{id}` | SecretInspect |
| `GET /secrets` | SecretList |
| `POST /secrets/{id}/update` | SecretUpdate |
| `POST /services/create` | ServiceCreate |
| `DELETE /services/{id}` | ServiceDelete |
| `GET /services/{id}` | ServiceInspect |
| `GET /services` | ServiceList |
| `GET /services/{id}/logs` | ServiceLogs |
| `POST /services/{id}/update` | ServiceUpdate |
| `POST /swarm/init` | SwarmInit |
| `GET /swarm` | SwarmInspect |
| `POST /swarm/join` | SwarmJoin |
| `POST /swarm/leave` | SwarmLeave |
| `POST /swarm/unlock` | SwarmUnlock |
| `GET /swarm/unlockkey` | SwarmUnlockkey |
| `POST /swarm/update` | SwarmUpdate |
| `GET /tasks/{id}` | TaskInspect |
| `GET /tasks` | TaskList |
| `GET /tasks/{id}/logs` | TaskLogs |

</details>

<details>
<summary>Unsupported operations (8)</summary>

| Request | Operation |
| --- | --- |
| `GET /containers/{id}/attach/ws` | ContainerAttachWebsocket |
| `POST /containers/{id}/update` | ContainerUpdate |
| `POST /commit` | ImageCommit |
| `POST /images/{name}/push` | ImagePush |
| `GET /images/search` | ImageSearch |
| `POST /networks/{id}/connect` | NetworkConnect |
| `POST /networks/{id}/disconnect` | NetworkDisconnect |
| `PUT /volumes/{name}` | VolumeUpdate |

</details>

<details>
<summary>Partial operations (51)</summary>

| Request | Operation |
| --- | --- |
| `POST /build/prune` | [BuildPrune](../src/wick/engine/prune.zig) |
| `GET /containers/{id}/archive` | [ContainerArchive](../src/wick/copy/Transaction.zig) |
| `HEAD /containers/{id}/archive` | [ContainerArchiveInfo](../src/wick/copy/Transaction.zig) |
| `POST /containers/{id}/attach` | [ContainerAttach](../src/wick/server.zig) |
| `POST /containers/create` | [ContainerCreate](../src/wick/server.zig) |
| `DELETE /containers/{id}` | [ContainerDelete](../src/wick/server.zig) |
| `POST /containers/{id}/exec` | [ContainerExec](../src/wick/server.zig) |
| `GET /containers/{id}/json` | [ContainerInspect](../src/wick/engine/Detached.zig) |
| `POST /containers/{id}/kill` | [ContainerKill](../src/wick/engine/Detached.zig) |
| `GET /containers/json` | [ContainerList](../src/wick/server.zig) |
| `GET /containers/{id}/logs` | [ContainerLogs](../src/wick/engine/Detached.zig) |
| `POST /containers/{id}/pause` | [ContainerPause](../src/wick/engine/Detached.zig) |
| `POST /containers/prune` | [ContainerPrune](../src/wick/engine/prune.zig) |
| `POST /containers/{id}/rename` | [ContainerRename](../src/wick/server.zig) |
| `POST /containers/{id}/resize` | [ContainerResize](../src/wick/engine/Detached.zig) |
| `POST /containers/{id}/restart` | [ContainerRestart](../src/wick/engine/Detached.zig) |
| `POST /containers/{id}/start` | [ContainerStart](../src/wick/server.zig) |
| `GET /containers/{id}/stats` | [ContainerStats](../src/wick/engine/Detached.zig) |
| `POST /containers/{id}/stop` | [ContainerStop](../src/wick/engine/Detached.zig) |
| `POST /containers/{id}/unpause` | [ContainerUnpause](../src/wick/engine/Detached.zig) |
| `POST /containers/{id}/wait` | [ContainerWait](../src/wick/server.zig) |
| `GET /distribution/{name}/json` | [DistributionInspect](../src/wick/images/distribution.zig) |
| `GET /exec/{id}/json` | [ExecInspect](../src/wick/engine/Exec.zig) |
| `POST /exec/{id}/resize` | [ExecResize](../src/wick/engine/Exec.zig) |
| `POST /exec/{id}/start` | [ExecStart](../src/wick/engine/Exec.zig) |
| `POST /images/create` | [ImageCreate](../src/wick/server.zig) |
| `DELETE /images/{name}` | [ImageDelete](../src/wick/images/catalog.zig) |
| `GET /images/get` | [ImageGetAll](../src/wick/images/archive.zig) |
| `GET /images/{name}/history` | [ImageHistory](../src/wick/images/catalog.zig) |
| `GET /images/{name}/json` | [ImageInspect](../src/wick/images/catalog.zig) |
| `GET /images/json` | [ImageList](../src/wick/images/catalog.zig) |
| `POST /images/load` | [ImageLoad](../src/wick/images/archive.zig) |
| `POST /images/prune` | [ImagePrune](../src/wick/images/Prune.zig) |
| `POST /images/{name}/tag` | [ImageTag](../src/wick/images/catalog.zig) |
| `POST /networks/create` | [NetworkCreate](../src/wick/network/ComposeNetwork.zig) |
| `DELETE /networks/{id}` | [NetworkDelete](../src/wick/network/ComposeNetwork.zig) |
| `GET /networks/{id}` | [NetworkInspect](../src/wick/network/ComposeNetwork.zig) |
| `GET /networks` | [NetworkList](../src/wick/network/ComposeNetwork.zig) |
| `POST /networks/prune` | [NetworkPrune](../src/wick/engine/prune.zig) |
| `PUT /containers/{id}/archive` | [PutContainerArchive](../src/wick/copy/Transaction.zig) |
| `GET /system/df` | [SystemDataUsage](../src/wick/server.zig) |
| `GET /events` | [SystemEvents](../src/wick/server.zig) |
| `GET /info` | [SystemInfo](../src/wick/server.zig) |
| `GET /_ping` | [SystemPing](../src/wick/server.zig) |
| `HEAD /_ping` | [SystemPingHead](../src/wick/server.zig) |
| `GET /version` | [SystemVersion](../src/wick/server.zig) |
| `POST /volumes/create` | [VolumeCreate](../src/wick/volumes/Volumes.zig) |
| `DELETE /volumes/{name}` | [VolumeDelete](../src/wick/volumes/Volumes.zig) |
| `GET /volumes/{name}` | [VolumeInspect](../src/wick/volumes/Volumes.zig) |
| `GET /volumes` | [VolumeList](../src/wick/volumes/Volumes.zig) |
| `POST /volumes/prune` | [VolumePrune](../src/wick/volumes/Volumes.zig) |

</details>

<details>
<summary>Unclassified operations (18)</summary>

| Request | Operation |
| --- | --- |
| `GET /containers/{id}/changes` | ContainerChanges |
| `GET /containers/{id}/export` | ContainerExport |
| `GET /containers/{id}/top` | ContainerTop |
| `GET /plugins/privileges` | GetPluginPrivileges |
| `POST /build` | ImageBuild |
| `GET /images/{name}/get` | ImageGet |
| `POST /plugins/create` | PluginCreate |
| `DELETE /plugins/{name}` | PluginDelete |
| `POST /plugins/{name}/disable` | PluginDisable |
| `POST /plugins/{name}/enable` | PluginEnable |
| `GET /plugins/{name}/json` | PluginInspect |
| `GET /plugins` | PluginList |
| `POST /plugins/pull` | PluginPull |
| `POST /plugins/{name}/push` | PluginPush |
| `POST /plugins/{name}/set` | PluginSet |
| `POST /plugins/{name}/upgrade` | PluginUpgrade |
| `POST /session` | Session |
| `POST /auth` | SystemAuth |

</details>

<details>
<summary>Container creation limits</summary>

These classifications apply to non-default values on `POST /containers/create` only.

- **HostConfig** — `BlkioDeviceReadBps`, `BlkioDeviceReadIOps`, `BlkioDeviceWriteBps`, `BlkioDeviceWriteIOps`, `BlkioWeightDevice`, `CpuCount`, `CpuPercent`, `IOMaximumBandwidth`, `IOMaximumIOps`, `Runtime` outside Wick’s scope.
- **ContainerConfig** — `Volumes` unsupported.
- **HostConfig** — `DeviceCgroupRules`, `DeviceRequests`, `Devices`, `GroupAdd`, `Privileged`, `Sysctls`, `VolumesFrom` unsupported.

See the [image process policy](DETACHED.md#image-process-policy) for capability and identity limits.

</details>

## What we tested

The [comparison suite](../src/wick/compose/compare.py) matched 46 projects across
352 configuration comparisons. Both tools rejected
46 invalid inputs. Error wording can differ. These fixtures do not test VM startup.
See [recorded cases and output fields](../src/wick/compat/compose/evidence.json).

## Reproduce

```sh
zig build wick-compat           # print the summary
zig build wick-compat-report    # write zig-out/compat/report.json and report.md
zig build wick-compat-check     # offline drift checks
zig build wick-compat-test      # compare with Docker Compose 5.8.1
```

See [maintenance instructions](CLI.md#compatibility-reports).

<!-- Generated by src/wick/compat/report.py. -->
