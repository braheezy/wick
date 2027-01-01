"""Reviewed boundaries. Missing entries are unclassified, never inferred from a CLI route."""

# Docker Swarm management is separate from local Compose secrets and configs.
SWARM_GROUPS = {"config", "node", "secret", "service", "stack", "swarm"}
SWARM_PATHS = {"configs", "nodes", "secrets", "services", "swarm", "tasks"}
EXCLUDED_COMPOSE_FLAGS = {"models"}
COMPOSE_FLAG_LIMITS = {
    **{path: {"dry-run": "Explicit false runs normally. Enabled dry runs fail before Engine access, matching Compose 5.8.1."}
       for path in ("bridge convert", "bridge transformations create", "bridge transformations list")},
    "publish": {"app": "Copies published service and job images by digest. No local build or source tag push."},
    "config": {
        "no-normalize": "Skips default names, networks and other normalization within supported project fields.",
        "resolve-image-digests": "Resolves project image references through supported registries.",
    },
}
# Follow excluded parent fields through the schema's shared definitions.
EXCLUDED_NESTED = (
    "deployment.", "generic_resources.", "devices.", "model.", "container_spec.models.",
    "container_spec.blkio_config.", "blkio_limit.", "blkio_weight.",
    "container_spec.credential_spec.", "gpus.",
)
EXCLUDED_FLAGS = set("""
    cpu-count cpu-percent io-maxbandwidth io-maxiops gpus runtime
    blkio-weight-device device-read-bps device-read-iops device-write-bps device-write-iops
""".split())

# src/wick/compose/model.zig, with include and extends handled before validation.
# Config hash and --no-path-resolution parity are offline evidence and do not
# establish runtime field support.
# Untyped config --no-interpolate output likewise does not promote runtime fields.
PROJECT = {
    "partial": "services jobs volumes networks secrets configs include name",
    "ignored": "version",
    "unsupported": "",
    "excluded": "models",
}
SERVICE = {
    "partial": """
        annotations attach build cap_add cap_drop cgroup cgroup_parent command configs container_name cpu_period cpu_quota cpu_rt_period cpu_rt_runtime cpus depends_on develop device_cgroup_rules devices
        entrypoint env_file environment expose extends external_links links extra_hosts group_add sysctls healthcheck
        dns dns_opt dns_search domainname hostname image init label_file labels logging mac_address mem_limit mem_reservation cpu_shares cpuset mem_swappiness memswap_limit oom_kill_disable oom_score_adj network_mode networks pid
        pids_limit platform ports pre_start post_start pre_stop profiles provider pull_policy pull_refresh_after restart scale secrets
        ipc isolation privileged security_opt uts read_only shm_size storage_opt tmpfs stdin_open stop_grace_period stop_signal tty ulimits umask use_api_socket user userns_mode volumes volumes_from working_dir
    """,
    "unsupported": "",
    "excluded": "blkio_config cpu_count cpu_percent credential_spec deploy gpus models runtime",
}
LIMITS = {
    "labels": "Service labels override image defaults. Up to 128 combined entries within 4 KiB. Image labels cannot supply Compose identity.",
    "restart": "Session-local restart policies, including any and none aliases. Retry counts fit uint32. One-off runs clear automatic restarts.",
    "healthcheck": "Launch supports up to 65535 retries, 32 command arguments and 2048 bytes. A start_interval requires start_period. A disabled probe overrides an inherited test.",
    "expose": "Config preserves private port strings. Launch accepts up to 128 distinct TCP or UDP port/protocol pairs including published targets and inherited image ports.",
    "ports": "Config accepts IPv4 and IPv6 host addresses and SCTP. Local publishing requires TCP or UDP, loopback or wildcard IPv4, and host or ingress mode.",
    "links": "Private DNS aliases, including numbered aliases and one-off service links. Up to 24 expanded pairs including external links. No legacy link environment variables.",
    "provider": "Configuration and selectors only. Startup does not execute external provider binaries.",
    "cpuset": "Lists and ranges in config. At launch, up to 128 bytes selecting CPU 0 on the single-vCPU guest.",
    "memswap_limit": "Combined RAM and swap ceiling with mem_limit, or -1 for no swap ceiling. The guest has no swap device.",
    "mem_swappiness": "0 through 100 in config. Only zero at launch on cgroup v2.",
    "oom_kill_disable": "Both booleans in config. The guest requires OOM handling at launch.",
    "oom_score_adj": "-1000 through 1000 for the workload, exec and health checks.",
    "cpu_rt_period": "Signed microseconds in config. Only zero at launch on cgroup v2.",
    "cpu_rt_runtime": "Signed microseconds in config. Only zero at launch on cgroup v2.",
    "cpu_period": "1000 through 1000000 microseconds, default 100000, without cpus.",
    "cpu_quota": "1000 microseconds through the Linux CFS bandwidth maximum or -1 for unlimited, without cpus.",
    "secrets": "Local file and environment sources. External grants fail before launch or solve. Driver metadata is preserved without plugin execution.",
    "configs": "External grants fail before launch. Read-only file binds retain host permissions. Inline and environment configs support numeric UID, GID and modes through 0777, up to eight files totaling 4096 bytes.",
    "init": "Managed images with a private PID namespace.",
    "sysctls": "At launch, private network namespace only. Bounded TCP timers, retries, SYN backlog, TIME_WAIT reuse, slow start after idle, somaxconn, nonlocal bind and ephemeral and unprivileged port ranges.",
    "group_add": "At launch, up to 16 nonzero image groups or GIDs with a private PID namespace.",
    "ulimits": "Config retains other limit names and values. Launch supports all 15 Docker names within guest hard limits. nice and rtprio require zero.",
    "umask": "Permission bits 0000 through 0777.",
    "volumes_from": "Service references select replica 1. Existing same-project containers can share named and anonymous volumes and live binds by name or ID. Excludes configs, secrets, tmpfs, image and control mounts.",
    "pre_start": "Ordered ephemeral containers before service bring-up, optionally per replica.",
    "post_start": "Noninteractive service exec after planned startup, without privileged execution.",
    "pre_stop": "Noninteractive service exec before planned shutdown, without privileged execution.",
    "shm_size": "Byte sizes through 64 MiB, charged in 4 KiB pages.",
    "pid": "Service joins select replica 1. Explicit container names and IDs select existing same-project replicas with private PID namespaces.",
    "ipc": "At launch, private and shareable IPC plus same-project joins to shareable services by service (replica 1) or existing container name or ID.",
    "uts": "At launch, private UTS namespace only.",
    "isolation": "At launch, explicit default isolation only on Linux.",
    "privileged": "Config retains both values. Privileged service containers remain unsupported at launch.",
    "security_opt": "At launch, only no-new-privileges, optionally set to true.",
    "attach": "Foreground up log selection. Explicit --attach overrides the service default and --no-attach wins.",
    "devices": "At launch, guest null, zero, tty, random and urandom at identical paths with rwm permissions.",
    "device_cgroup_rules": "At launch, exact rwm character rules for the five built-in guest devices.",
    "cgroup": "Host uses the guest namespace. Private roots the process view at the service cgroup.",
    "userns_mode": "At launch, host only, using the Linux guest user namespace with normal UID restrictions.",
    "cgroup_parent": "Managed pool cgroupfs paths, up to 96 bytes and four components.",
    "tmpfs": "Up to four private targets with size, mode, numeric uid and gid, and read-only access, sharing 16 MiB per container in 4 KiB pages. Always nodev, nosuid and noexec.",
    "storage_opt": "Config preserves driver options. Launch accepts size for a private memory-backed overlay upper with byte sizes through 64 MiB, charged in 4 KiB pages.",
    "cap_add": "At launch, only NET_ADMIN, NET_BIND_SERVICE, SYS_NICE and SYS_TIME.",
    "cap_drop": "Linux 6.12 capability names or ALL. Named drops cannot overlap explicit additions at launch.",
    "network_mode": "At launch, host, none and same-project service targets. Service joins select replica 1. Explicit names and IDs select existing same-project replicas with private networking in a managed pool.",
    "stdin_open": "Managed services accept live pipe and terminal input with compose attach. Compose run overrides this field with --interactive.",
    "tty": "Managed service terminals, including fresh terminals on manual restarts and policy retries. Compose run supports CLI terminal allocation.",
    "depends_on": "Optional job and health failures are tolerated. Engine and transport errors still abort startup.",
    "volumes": "Up to eight mounts per container including anonymous image VOLUME targets in volume-enabled pools. Offline plans omit image defaults.",
    "image": "Config digest resolution uses Docker Hub or GitLab.com service images.",
    "user": "At launch, explicit UID zero is rejected.",
}

# An endpoint here has a handler, not necessarily all Docker options or responses.
# Paths point at dispatch or the responsible implementation.
# SystemEvents streams container events, including filtered, time-bounded replay.
HANDLERS = {
    "server.zig": """ContainerCreate ContainerList ContainerStart ContainerDelete
        ContainerWait ContainerAttach ContainerExec ContainerRename ImageCreate
        SystemInfo SystemVersion SystemPing SystemPingHead SystemEvents SystemDataUsage""",
    "engine/Detached.zig": """ContainerInspect ContainerLogs ContainerStats ContainerResize
        ContainerPause ContainerUnpause ContainerKill ContainerRestart ContainerStop""",
    # ExecStart accepts attached streams or detached exec, one active
    # command per container. ExecInspect retains bounded exit history.
    # Docker exec detach keys are consumed by the CLI on interactive TTY streams.
    # Compose exec accepts the hidden tty flag without changing terminal selection
    # (v5.8.1 cmd/compose/exec.go). Compose run uses Tty on its one-off
    # create request and raw attachment; the service YAML tty field is separate.
    # Native and Compose exec forward the privileged flag. Managed exec grants
    # only the four reviewed capability additions in private PID and network namespaces.
    "engine/Exec.zig": "ExecStart ExecInspect ExecResize",
    "copy/Transaction.zig": "ContainerArchiveInfo ContainerArchive PutContainerArchive ContainerExport ContainerTop",
    "engine/prune.zig": "BuildPrune ContainerPrune NetworkPrune",
    "images/push.zig": "ImagePush",
    "images/distribution.zig": "DistributionInspect",
    "images/catalog.zig": "ImageList ImageInspect ImageTag ImageDelete ImageHistory",
    "images/Commit.zig": "ImageCommit",
    "images/archive.zig": "ImageGetAll ImageLoad",
    "images/Prune.zig": "ImagePrune",
    "volumes/Volumes.zig": "VolumeList VolumeCreate VolumeInspect VolumeDelete VolumePrune",
    "network/ComposeNetwork.zig": "NetworkCreate NetworkList NetworkInspect NetworkDelete",
}
MISSING = """NetworkConnect NetworkDisconnect ContainerUpdate ContainerAttachWebsocket
    ImageSearch VolumeUpdate"""

# Only for POST /containers/create. Do not transfer these judgments to inspect.
CREATE = {
    "ContainerConfig": {
        "partial": "Image Cmd Entrypoint Env ExposedPorts User Hostname Domainname WorkingDir Healthcheck Labels StopSignal StopTimeout Tty OpenStdin AttachStdin AttachStdout AttachStderr",
        "unsupported": "Volumes",
    },
    "HostConfig": {
        "partial": """NetworkMode RestartPolicy LogConfig Dns DnsOptions DnsSearch ExtraHosts Links Binds Mounts VolumesFrom CapAdd CapDrop SecurityOpt GroupAdd Sysctls Ulimits Init
            ReadonlyRootfs AutoRemove PortBindings PublishAllPorts PidMode Devices DeviceCgroupRules UsernsMode CgroupnsMode ShmSize StorageOpt Tmpfs Memory MemoryReservation CpusetCpus MemorySwap MemorySwappiness OomScoreAdj OomKillDisable CpuShares NanoCpus CpuPeriod CpuQuota PidsLimit Annotations BlkioWeight CgroupParent""",
        "excluded": """CpuCount CpuPercent IOMaximumBandwidth IOMaximumIOps Runtime
            BlkioWeightDevice BlkioDeviceReadBps BlkioDeviceReadIOps BlkioDeviceWriteBps BlkioDeviceWriteIOps""",
        "unsupported": "Privileged DeviceRequests",
    },
}

# builder/{buildx,profiles,options,worker}.zig and runtime/manifests.zig.
# Quiet build still reports the exported image identifier; Compose Bake
# uses its quiet mode internally to suppress only build progress.
BUILDX = {
    "build": """build-arg build-context builder cache-from cache-to cgroup-parent file label load metadata-file
                network no-cache output platform progress pull push quiet secret ssh tag target
                attest sbom provenance""",
    "bake": "builder file load metadata-file no-cache print progress pull push set sbom provenance",
    "create": "bootstrap driver name use",
    "inspect": "bootstrap",
    "ls": "",
    "rm": "",
    "use": "",
    "version": "",
    "imagetools create": "annotation dry-run tag",
    "imagetools inspect": "format raw",
}

# Count attributes consumed by builder/{plan,selection,solve}.zig, not pass-through keys.
BAKE_TARGET = {
    "partial": """args cache-from cache-to context contexts dockerfile dockerfile-inline inherits
                  labels matrix name network no-cache output platforms pull secret ssh tags target attest
                  extra-hosts no-cache-filter shm-size ulimits""",
    "unsupported": """annotations call description entitlements policy resources""",
}

# Schema definition paths. Count each declared property once, including
# properties inside arrays and mapping values. Unreviewed keys get no credit.
NESTED = {
    "service.provider": "type options",
    "pre_start_hook": "per_replica",
    "service_hook": "command user working_dir environment privileged",
    "container_spec.devices": "source target permissions",
    "job": "profiles extends triggers",
    "job.extends": "service file",
    "job.triggers": "manual schedule",
    "schedule": "cron timezone concurrency missed_fires",
    "container_spec.logging": "driver options",
    "container_spec.networks": "aliases driver_opts interface_name mac_address ipv4_address ipv6_address link_local_ips priority gw_priority use_service_name_alias",
    "container_spec.volumes": "type source target read_only consistency bind volume tmpfs image",
    "container_spec.volumes.image": "subpath",
    "container_spec.volumes.bind": "create_host_path propagation recursive selinux",
    "container_spec.volumes.tmpfs": "size mode",
    "container_spec.volumes.volume": "nocopy labels subpath",
    "service.extends": "service file",
    "healthcheck": "disable interval retries test timeout start_period start_interval",
    "development": "watch",
    "development.watch": "ignore include path action target exec initial_sync",
    "network": "name labels driver driver_opts ipam external enable_ipv4 enable_ipv6 internal attachable",
    "network.external": "name",
    "volume": "name driver driver_opts external labels",
    "volume.external": "name",
    "network.ipam": "driver config options",
    "network.ipam.config": "subnet gateway ip_range aux_addresses",
    "config": "file name labels content environment external template_driver",
    "config.external": "name",
    "secret": "file environment name labels external template_driver driver driver_opts",
    "secret.external": "name",
    "service_config_or_secret": "source target uid gid mode",
    "include": "path project_directory env_file",
    "env_file": "path required format",
    "ulimits": "hard soft",
    "workload_spec.build": """context dockerfile dockerfile_inline target args labels
                             additional_contexts tags platforms network isolation privileged entitlements no_cache pull secrets sbom provenance ssh
                             cache_from cache_to no_cache_filter shm_size extra_hosts ulimits""",
    "workload_spec.depends_on": "condition required restart",
    "workload_spec.ports": "target published protocol host_ip mode name app_protocol",
}
