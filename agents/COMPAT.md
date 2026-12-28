# Wick compatibility

Start with the command or field your project uses. A parser match means Wick
accepts at least one form. Values, combinations and runtime behavior can still differ.

README percentages count leaf commands with handlers and accepted flags per leaf,
including inherited flags even on unsupported commands. Global rows and command
groups are excluded. Docker build flags count when accepted by the Buildx build parser.
Compose YAML counts project and service keys separately, excluding nested options.
Bake counts target attributes only. Ignored keys receive no credit.

## Compose projects

Check the file limits first if a service fails during configuration.
Inspection commands can skip service settings they don’t need.

<details>
<summary>Compose file limits</summary>

These classifications apply to configuration and launch. Partial means
Wick handles some forms. The list of restrictions is not exhaustive.

- `cap_add` — Only NET_ADMIN, NET_BIND_SERVICE, SYS_NICE and SYS_TIME.
- `cap_drop` — Only ALL.
- `depends_on` — Optional dependencies and restart propagation are unsupported.
- `network_mode` — Only host and none.
- `user` — Explicit UID zero is rejected.
- `volumes` — Up to eight mounts per container.

**Unsupported project fields**

`configs`, `jobs`, `models`

**Ignored project fields**

`version`

**Unsupported service fields**

`annotations`, `attach`, `blkio_config`, `cgroup`, `cgroup_parent`, `configs`, `cpu_count`, `cpu_percent`, `cpu_period`, `cpu_quota`, `cpu_rt_period`, `cpu_rt_runtime`, `cpu_shares`, `cpuset`, `credential_spec`, `device_cgroup_rules`, `devices`, `dns`, `dns_opt`, `dns_search`, `domainname`, `external_links`, `gpus`, `group_add`, `init`, `ipc`, `isolation`, `links`, `logging`, `mac_address`, `mem_reservation`, `mem_swappiness`, `memswap_limit`, `models`, `oom_kill_disable`, `oom_score_adj`, `post_start`, `pre_start`, `pre_stop`, `privileged`, `provider`, `pull_refresh_after`, `read_only`, `runtime`, `security_opt`, `shm_size`, `storage_opt`, `sysctls`, `tmpfs`, `tty`, `ulimits`, `umask`, `use_api_socket`, `userns_mode`, `uts`, `volumes_from`

**Partially supported service fields**

`build`, `cap_add`, `cap_drop`, `command`, `container_name`, `cpus`, `depends_on`, `deploy`, `develop`, `entrypoint`, `env_file`, `environment`, `expose`, `extends`, `extra_hosts`, `healthcheck`, `hostname`, `image`, `label_file`, `labels`, `mem_limit`, `network_mode`, `networks`, `pid`, `pids_limit`, `platform`, `ports`, `profiles`, `pull_policy`, `restart`, `scale`, `secrets`, `stdin_open`, `stop_grace_period`, `stop_signal`, `user`, `volumes`, `working_dir`

</details>

## Command reference

Counts include inherited options in each command scope.
Aliases and Wick extensions are excluded. A group can have working subcommands
even when the group itself has no direct handler.

<details>
<summary>Missing compose up flags</summary>

`--abort-on-container-exit`, `--abort-on-container-failure`, `--always-recreate-deps`, `--attach`, `--attach-dependencies`, `--exit-code-from`, `--menu`, `--no-attach`, `--no-start`, `--pull`, `--quiet-build`, `--quiet-pull`, `--wait-timeout`, `--yes`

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
<summary>build — 8 of 19 flags accepted</summary>

**Accepted**

`--build-arg`, `--builder`, `--dry-run`, `--no-cache`, `--print`, `--progress`, `--pull`, `--with-dependencies`

**Unsupported**

`--check`, `--compress`, `--force-rm`, `--memory`, `--no-rm`, `--parallel`, `--provenance`, `--push`, `--quiet`, `--sbom`, `--ssh`

</details>

<details>
<summary>config — 8 of 20 flags accepted</summary>

**Accepted**

`--format`, `--images`, `--networks`, `--no-env-resolution`, `--profiles`, `--quiet`, `--services`, `--volumes`

**Unsupported**

`--dry-run`, `--environment`, `--hash`, `--lock-image-digests`, `--models`, `--no-consistency`, `--no-interpolate`, `--no-normalize`, `--no-path-resolution`, `--output`, `--resolve-image-digests`, `--variables`

</details>

<details>
<summary>down — 4 of 5 flags accepted</summary>

**Accepted**

`--dry-run`, `--remove-orphans`, `--timeout`, `--volumes`

**Unsupported**

`--rmi`

</details>

<details>
<summary>exec — 5 of 10 flags accepted</summary>

**Accepted**

`--env`, `--index`, `--no-tty`, `--user`, `--workdir`

**Unsupported**

`--detach`, `--dry-run`, `--interactive`, `--privileged`, `--tty`

</details>

<details>
<summary>logs — 6 of 9 flags accepted</summary>

**Accepted**

`--follow`, `--index`, `--no-color`, `--no-log-prefix`, `--tail`, `--timestamps`

**Unsupported**

`--dry-run`, `--since`, `--until`

</details>

<details>
<summary>ps — 5 of 9 flags accepted</summary>

**Accepted**

`--all`, `--format`, `--quiet`, `--services`, `--status`

**Unsupported**

`--dry-run`, `--filter`, `--no-trunc`, `--orphans`

</details>

<details>
<summary>pull — 6 of 8 flags accepted</summary>

**Accepted**

`--dry-run`, `--ignore-buildable`, `--ignore-pull-failures`, `--include-deps`, `--policy`, `--quiet`

**Unsupported**

`--no-parallel`, `--parallel`

</details>

<details>
<summary>restart — 2 of 3 flags accepted</summary>

**Accepted**

`--dry-run`, `--timeout`

**Unsupported**

`--no-deps`

</details>

<details>
<summary>run — 7 of 27 flags accepted</summary>

**Accepted**

`--build`, `--env`, `--no-deps`, `--no-tty`, `--rm`, `--service-ports`, `--workdir`

**Unsupported**

`--cap-add`, `--cap-drop`, `--detach`, `--dry-run`, `--entrypoint`, `--env-from-file`, `--interactive`, `--label`, `--name`, `--no-recreate`, `--publish`, `--pull`, `--quiet`, `--quiet-build`, `--quiet-pull`, `--remove-orphans`, `--tty`, `--use-aliases`, `--user`, `--volume`

</details>

<details>
<summary>start — 1 of 3 flags accepted</summary>

**Accepted**

`--dry-run`

**Unsupported**

`--wait`, `--wait-timeout`

</details>

<details>
<summary>stop — 2 of 2 flags accepted</summary>

**Accepted**

`--dry-run`, `--timeout`

**Unsupported**

None

</details>

<details>
<summary>up — 16 of 30 flags accepted</summary>

**Accepted**

`--build`, `--detach`, `--dry-run`, `--force-recreate`, `--no-build`, `--no-color`, `--no-deps`, `--no-log-prefix`, `--no-recreate`, `--remove-orphans`, `--renew-anon-volumes`, `--scale`, `--timeout`, `--timestamps`, `--wait`, `--watch`

**Unsupported**

`--abort-on-container-exit`, `--abort-on-container-failure`, `--always-recreate-deps`, `--attach`, `--attach-dependencies`, `--exit-code-from`, `--menu`, `--no-attach`, `--no-start`, `--pull`, `--quiet-build`, `--quiet-pull`, `--wait-timeout`, `--yes`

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

`alpha`, `alpha generate`, `alpha viz`, `attach`, `bridge`, `bridge convert`, `bridge transformations`, `bridge transformations create`, `bridge transformations list`, `commit`, `cp`, `create`, `docker-cli-plugin-hooks`, `events`, `export`, `images`, `kill`, `ls`, `pause`, `port`, `publish`, `push`, `rm`, `scale`, `stats`, `top`, `unpause`, `volumes`, `wait`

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
<summary>attach — 1 of 3 flags accepted</summary>

**Accepted**

`--no-stdin`

**Unsupported**

`--detach-keys`, `--sig-proxy`

</details>

<details>
<summary>container attach — 1 of 3 flags accepted</summary>

**Accepted**

`--no-stdin`

**Unsupported**

`--detach-keys`, `--sig-proxy`

</details>

<details>
<summary>container cp — 0 of 3 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--archive`, `--follow-link`, `--quiet`

</details>

<details>
<summary>container create — 25 of 104 flags accepted</summary>

**Accepted**

`--cap-add`, `--cap-drop`, `--cpus`, `--entrypoint`, `--env`, `--hostname`, `--interactive`, `--ip`, `--label`, `--memory`, `--mount`, `--name`, `--net`, `--network`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--rm`, `--stop-signal`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--add-host`, `--annotation`, `--attach`, `--blkio-weight`, `--blkio-weight-device`, `--cgroup-parent`, `--cgroupns`, `--cidfile`, `--cpu-count`, `--cpu-percent`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--device`, `--device-cgroup-rule`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--env-file`, `--expose`, `--gpus`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--io-maxbandwidth`, `--io-maxiops`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--label-file`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--net-alias`, `--network-alias`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--runtime`, `--security-opt`, `--shm-size`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--tmpfs`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

</details>

- container diff — no local flags
<details>
<summary>container exec — 5 of 9 flags accepted</summary>

**Accepted**

`--env`, `--interactive`, `--tty`, `--user`, `--workdir`

**Unsupported**

`--detach`, `--detach-keys`, `--env-file`, `--privileged`

</details>

<details>
<summary>container export — 1 of 1 flags accepted</summary>

**Accepted**

`--output`

**Unsupported**

None

</details>

<details>
<summary>container inspect — 1 of 2 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

`--size`

</details>

<details>
<summary>container kill — 1 of 1 flags accepted</summary>

**Accepted**

`--signal`

**Unsupported**

None

</details>

<details>
<summary>container logs — 5 of 6 flags accepted</summary>

**Accepted**

`--follow`, `--since`, `--tail`, `--timestamps`, `--until`

**Unsupported**

`--details`

</details>

<details>
<summary>container ls — 5 of 8 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--last`, `--latest`, `--size`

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
<summary>container rm — 1 of 3 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

`--link`, `--volumes`

</details>

<details>
<summary>container run — 26 of 107 flags accepted</summary>

**Accepted**

`--cap-add`, `--cap-drop`, `--cpus`, `--detach`, `--entrypoint`, `--env`, `--hostname`, `--interactive`, `--ip`, `--label`, `--memory`, `--mount`, `--name`, `--net`, `--network`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--rm`, `--stop-signal`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--add-host`, `--annotation`, `--attach`, `--blkio-weight`, `--blkio-weight-device`, `--cgroup-parent`, `--cgroupns`, `--cidfile`, `--cpu-count`, `--cpu-percent`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--detach-keys`, `--device`, `--device-cgroup-rule`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--env-file`, `--expose`, `--gpus`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--io-maxbandwidth`, `--io-maxiops`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--label-file`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--net-alias`, `--network-alias`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--runtime`, `--security-opt`, `--shm-size`, `--sig-proxy`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--tmpfs`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

</details>

<details>
<summary>container start — 0 of 5 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--attach`, `--checkpoint`, `--checkpoint-dir`, `--detach-keys`, `--interactive`

</details>

<details>
<summary>container stats — 2 of 4 flags accepted</summary>

**Accepted**

`--format`, `--no-stream`

**Unsupported**

`--all`, `--no-trunc`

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
<summary>context create — 2 of 3 flags accepted</summary>

**Accepted**

`--description`, `--docker`

**Unsupported**

`--from`

</details>

<details>
<summary>context inspect — 0 of 1 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--format`

</details>

<details>
<summary>context ls — 0 of 2 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--format`, `--quiet`

</details>

<details>
<summary>context rm — 0 of 1 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--force`

</details>

- context show — no local flags
- context use — no local flags
<details>
<summary>cp — 0 of 3 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--archive`, `--follow-link`, `--quiet`

</details>

<details>
<summary>create — 25 of 104 flags accepted</summary>

**Accepted**

`--cap-add`, `--cap-drop`, `--cpus`, `--entrypoint`, `--env`, `--hostname`, `--interactive`, `--ip`, `--label`, `--memory`, `--mount`, `--name`, `--net`, `--network`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--rm`, `--stop-signal`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--add-host`, `--annotation`, `--attach`, `--blkio-weight`, `--blkio-weight-device`, `--cgroup-parent`, `--cgroupns`, `--cidfile`, `--cpu-count`, `--cpu-percent`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--device`, `--device-cgroup-rule`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--env-file`, `--expose`, `--gpus`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--io-maxbandwidth`, `--io-maxiops`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--label-file`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--net-alias`, `--network-alias`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--runtime`, `--security-opt`, `--shm-size`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--tmpfs`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

</details>

- diff — no local flags
<details>
<summary>events — 0 of 4 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--filter`, `--format`, `--since`, `--until`

</details>

<details>
<summary>exec — 5 of 9 flags accepted</summary>

**Accepted**

`--env`, `--interactive`, `--tty`, `--user`, `--workdir`

**Unsupported**

`--detach`, `--detach-keys`, `--env-file`, `--privileged`

</details>

<details>
<summary>export — 1 of 1 flags accepted</summary>

**Accepted**

`--output`

**Unsupported**

None

</details>

<details>
<summary>history — 1 of 5 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

`--human`, `--no-trunc`, `--platform`, `--quiet`

</details>

<details>
<summary>image history — 1 of 5 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

`--human`, `--no-trunc`, `--platform`, `--quiet`

</details>

<details>
<summary>image inspect — 1 of 2 flags accepted</summary>

**Accepted**

`--format`

**Unsupported**

`--platform`

</details>

<details>
<summary>image load — 1 of 3 flags accepted</summary>

**Accepted**

`--input`

**Unsupported**

`--platform`, `--quiet`

</details>

<details>
<summary>image ls — 5 of 7 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--digests`, `--tree`

</details>

<details>
<summary>image prune — 3 of 3 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--force`

**Unsupported**

None

</details>

<details>
<summary>image pull — 1 of 4 flags accepted</summary>

**Accepted**

`--quiet`

**Unsupported**

`--all-tags`, `--disable-content-trust`, `--platform`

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
<summary>images — 5 of 7 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--digests`, `--tree`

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
<summary>load — 1 of 3 flags accepted</summary>

**Accepted**

`--input`

**Unsupported**

`--platform`, `--quiet`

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
<summary>logs — 5 of 6 flags accepted</summary>

**Accepted**

`--follow`, `--since`, `--tail`, `--timestamps`, `--until`

**Unsupported**

`--details`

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
<summary>network ls — 3 of 4 flags accepted</summary>

**Accepted**

`--filter`, `--format`, `--quiet`

**Unsupported**

`--no-trunc`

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
<summary>ps — 5 of 8 flags accepted</summary>

**Accepted**

`--all`, `--filter`, `--format`, `--no-trunc`, `--quiet`

**Unsupported**

`--last`, `--latest`, `--size`

</details>

<details>
<summary>pull — 1 of 4 flags accepted</summary>

**Accepted**

`--quiet`

**Unsupported**

`--all-tags`, `--disable-content-trust`, `--platform`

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
<summary>rm — 1 of 3 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

`--link`, `--volumes`

</details>

<details>
<summary>rmi — 1 of 3 flags accepted</summary>

**Accepted**

`--force`

**Unsupported**

`--no-prune`, `--platform`

</details>

<details>
<summary>run — 26 of 107 flags accepted</summary>

**Accepted**

`--cap-add`, `--cap-drop`, `--cpus`, `--detach`, `--entrypoint`, `--env`, `--hostname`, `--interactive`, `--ip`, `--label`, `--memory`, `--mount`, `--name`, `--net`, `--network`, `--pid`, `--pids-limit`, `--platform`, `--privileged`, `--publish`, `--rm`, `--stop-signal`, `--tty`, `--user`, `--volume`, `--workdir`

**Unsupported**

`--add-host`, `--annotation`, `--attach`, `--blkio-weight`, `--blkio-weight-device`, `--cgroup-parent`, `--cgroupns`, `--cidfile`, `--cpu-count`, `--cpu-percent`, `--cpu-period`, `--cpu-quota`, `--cpu-rt-period`, `--cpu-rt-runtime`, `--cpu-shares`, `--cpuset-cpus`, `--cpuset-mems`, `--detach-keys`, `--device`, `--device-cgroup-rule`, `--device-read-bps`, `--device-read-iops`, `--device-write-bps`, `--device-write-iops`, `--disable-content-trust`, `--dns`, `--dns-opt`, `--dns-option`, `--dns-search`, `--domainname`, `--env-file`, `--expose`, `--gpus`, `--group-add`, `--health-cmd`, `--health-interval`, `--health-retries`, `--health-start-interval`, `--health-start-period`, `--health-timeout`, `--init`, `--io-maxbandwidth`, `--io-maxiops`, `--ip6`, `--ipc`, `--isolation`, `--kernel-memory`, `--label-file`, `--link`, `--link-local-ip`, `--log-driver`, `--log-opt`, `--mac-address`, `--memory-reservation`, `--memory-swap`, `--memory-swappiness`, `--net-alias`, `--network-alias`, `--no-healthcheck`, `--oom-kill-disable`, `--oom-score-adj`, `--publish-all`, `--pull`, `--quiet`, `--read-only`, `--restart`, `--runtime`, `--security-opt`, `--shm-size`, `--sig-proxy`, `--stop-timeout`, `--storage-opt`, `--sysctl`, `--tmpfs`, `--ulimit`, `--umask`, `--use-api-socket`, `--userns`, `--uts`, `--volume-driver`, `--volumes-from`

</details>

<details>
<summary>save — 1 of 2 flags accepted</summary>

**Accepted**

`--output`

**Unsupported**

`--platform`

</details>

<details>
<summary>start — 0 of 5 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--attach`, `--checkpoint`, `--checkpoint-dir`, `--detach-keys`, `--interactive`

</details>

<details>
<summary>stats — 2 of 4 flags accepted</summary>

**Accepted**

`--format`, `--no-stream`

**Unsupported**

`--all`, `--no-trunc`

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
<summary>system events — 0 of 4 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--filter`, `--format`, `--since`, `--until`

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

**No direct handler**

`bake`, `builder`, `builder build`, `builder prune`, `checkpoint`, `checkpoint create`, `checkpoint ls`, `checkpoint rm`, `commit`, `config`, `config create`, `config inspect`, `config ls`, `config rm`, `container`, `container commit`, `container update`, `context export`, `context import`, `context update`, `image`, `image import`, `image push`, `import`, `manifest`, `manifest annotate`, `manifest create`, `manifest inspect`, `manifest push`, `manifest rm`, `network`, `network connect`, `network disconnect`, `node`, `node demote`, `node inspect`, `node ls`, `node promote`, `node ps`, `node rm`, `node update`, `plugin`, `plugin create`, `plugin disable`, `plugin enable`, `plugin inspect`, `plugin install`, `plugin ls`, `plugin push`, `plugin rm`, `plugin set`, `plugin upgrade`, `push`, `search`, `secret`, `secret create`, `secret inspect`, `secret ls`, `secret rm`, `service`, `service create`, `service inspect`, `service logs`, `service ls`, `service ps`, `service rm`, `service rollback`, `service scale`, `service update`, `stack`, `stack config`, `stack deploy`, `stack ls`, `stack ps`, `stack rm`, `stack services`, `swarm`, `swarm ca`, `swarm init`, `swarm join`, `swarm join-token`, `swarm leave`, `swarm unlock`, `swarm unlock-key`, `swarm update`, `system`, `system dial-stdio`, `update`, `volume`, `volume update`

Delegated to Buildx — `build`, `image build`

</details>

<details>
<summary>Buildx 0.39.1 commands and flags</summary>

<details>
<summary>bake — 10 of 20 flags accepted</summary>

**Accepted**

`--builder`, `--file`, `--load`, `--metadata-file`, `--no-cache`, `--print`, `--progress`, `--pull`, `--push`, `--set`

**Unsupported**

`--allow`, `--call`, `--check`, `--debug`, `--jobs`, `--list`, `--policy`, `--provenance`, `--sbom`, `--var`

</details>

<details>
<summary>build — 21 of 37 flags accepted</summary>

**Accepted**

`--build-arg`, `--build-context`, `--builder`, `--cache-from`, `--cache-to`, `--file`, `--label`, `--load`, `--metadata-file`, `--network`, `--no-cache`, `--output`, `--platform`, `--progress`, `--pull`, `--push`, `--quiet`, `--secret`, `--ssh`, `--tag`, `--target`

**Unsupported**

`--add-host`, `--allow`, `--annotation`, `--attest`, `--call`, `--cgroup-parent`, `--check`, `--debug`, `--iidfile`, `--no-cache-filter`, `--policy`, `--provenance`, `--resource`, `--sbom`, `--shm-size`, `--ulimit`

</details>

<details>
<summary>create — 4 of 13 flags accepted</summary>

**Accepted**

`--bootstrap`, `--driver`, `--name`, `--use`

**Unsupported**

`--append`, `--buildkitd-config`, `--buildkitd-flags`, `--debug`, `--driver-opt`, `--leave`, `--node`, `--platform`, `--timeout`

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
<summary>ls — 0 of 4 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--debug`, `--format`, `--no-trunc`, `--timeout`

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
<summary>version — 0 of 1 flags accepted</summary>

**Accepted**

None

**Unsupported**

`--debug`

</details>


**No direct handler**

`dap build`, `dial-stdio`, `du`, `history export`, `history import`, `history inspect attachment`, `history logs`, `history ls`, `history open`, `history rm`, `history trace`, `policy eval`, `policy test`, `prune`, `replay build`, `stop`

</details>

<details>
<summary>Bake target attributes (HCL and JSON)</summary>

**Partially supported**

`args`, `cache-from`, `cache-to`, `context`, `contexts`, `dockerfile`, `dockerfile-inline`, `inherits`, `labels`, `matrix`, `name`, `network`, `no-cache`, `output`, `platforms`, `pull`, `secret`, `ssh`, `tags`, `target`

**Unsupported**

`annotations`, `attest`, `call`, `description`, `entitlements`, `extra-hosts`, `no-cache-filter`, `policy`, `resources`, `shm-size`, `ulimits`

</details>

## Engine API 1.52

Partial means a handler exists. Unclassified means we haven’t assessed the operation.
The [upstream inventory](../src/wick/compat/engine.json) includes request and response schemas.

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
<summary>Partial operations (49)</summary>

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
| `GET /exec/{id}/json` | [ExecInspect](../src/wick/engine/Exec.zig) |
| `POST /exec/{id}/resize` | [ExecResize](../src/wick/engine/Exec.zig) |
| `POST /exec/{id}/start` | [ExecStart](../src/wick/engine/Exec.zig) |
| `POST /images/create` | [ImageCreate](../src/wick/server.zig) |
| `DELETE /images/{name}` | [ImageDelete](../src/wick/images/catalog.zig) |
| `GET /images/get` | [ImageGetAll](../src/wick/images/archive.zig) |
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
<summary>Unclassified operations (50)</summary>

| Request | Operation |
| --- | --- |
| `POST /configs/create` | ConfigCreate |
| `DELETE /configs/{id}` | ConfigDelete |
| `GET /configs/{id}` | ConfigInspect |
| `GET /configs` | ConfigList |
| `POST /configs/{id}/update` | ConfigUpdate |
| `GET /containers/{id}/changes` | ContainerChanges |
| `GET /containers/{id}/export` | ContainerExport |
| `GET /containers/{id}/top` | ContainerTop |
| `GET /distribution/{name}/json` | DistributionInspect |
| `GET /plugins/privileges` | GetPluginPrivileges |
| `POST /build` | ImageBuild |
| `GET /images/{name}/get` | ImageGet |
| `GET /images/{name}/history` | ImageHistory |
| `DELETE /nodes/{id}` | NodeDelete |
| `GET /nodes/{id}` | NodeInspect |
| `GET /nodes` | NodeList |
| `POST /nodes/{id}/update` | NodeUpdate |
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
| `POST /session` | Session |
| `POST /swarm/init` | SwarmInit |
| `GET /swarm` | SwarmInspect |
| `POST /swarm/join` | SwarmJoin |
| `POST /swarm/leave` | SwarmLeave |
| `POST /swarm/unlock` | SwarmUnlock |
| `GET /swarm/unlockkey` | SwarmUnlockkey |
| `POST /swarm/update` | SwarmUpdate |
| `POST /auth` | SystemAuth |
| `GET /tasks/{id}` | TaskInspect |
| `GET /tasks` | TaskList |
| `GET /tasks/{id}/logs` | TaskLogs |

</details>

<details>
<summary>Container creation limits</summary>

These classifications apply to non-default values on `POST /containers/create` only.

- **ContainerConfig** — `Volumes` unsupported.
- **HostConfig** — `DeviceCgroupRules`, `DeviceRequests`, `Devices`, `GroupAdd`, `Privileged`, `Sysctls`, `VolumesFrom` unsupported.

See the [image process policy](DETACHED.md#image-process-policy) for capability and identity limits.

</details>

## What we tested

The [comparison suite](../src/wick/compose/compare.py) matched 40 projects across
249 configuration comparisons. Both tools rejected
34 invalid inputs. Error wording can differ. These fixtures do not test VM startup.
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
