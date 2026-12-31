"""Reviewed boundaries. Missing entries are unclassified, never inferred from a CLI route."""

# Docker Swarm management is separate from local Compose secrets and configs.
SWARM_GROUPS = {"config", "node", "secret", "service", "stack", "swarm"}
SWARM_PATHS = {"configs", "nodes", "secrets", "services", "swarm", "tasks"}
EXCLUDED_COMPOSE_FLAGS = {"models"}
COMPOSE_FLAG_LIMITS = {
    "config": {
        "no-normalize": "Variable inventory mode only.",
        "resolve-image-digests": "Variable inventory mode only; no registry requests.",
    },
}
EXCLUDED_NESTED = ("deployment.", "model.", "container_spec.models.")
EXCLUDED_FLAGS = set("""
    cpu-count cpu-percent io-maxbandwidth io-maxiops gpus runtime
    blkio-weight-device device-read-bps device-read-iops device-write-bps device-write-iops
""".split())

# src/wick/compose/model.zig, with include and extends handled before validation.
# Config hash and --no-path-resolution parity are offline evidence and do not
# establish runtime field support.
# Untyped config --no-interpolate output likewise does not promote runtime fields.
PROJECT = {
    "partial": "services volumes networks secrets include name",
    "ignored": "version",
    "unsupported": "jobs configs",
    "excluded": "models",
}
# The up --attach CLI registration is independent of the unsupported YAML attach field.
SERVICE = {
    "partial": """
        build cap_add cap_drop cgroup_parent command container_name cpus depends_on develop
        entrypoint env_file environment expose extends extra_hosts healthcheck
        hostname image label_file labels mem_limit network_mode networks pid
        pids_limit platform ports profiles pull_policy restart scale secrets
        read_only tmpfs stdin_open stop_grace_period stop_signal tty user volumes working_dir
    """,
    "unsupported": """
        annotations attach cgroup configs cpu_period cpu_quota cpu_rt_period cpu_rt_runtime cpu_shares
        cpuset device_cgroup_rules devices dns dns_opt dns_search
        domainname external_links group_add init ipc isolation links logging
        mac_address mem_reservation mem_swappiness memswap_limit oom_kill_disable
        oom_score_adj post_start pre_start pre_stop privileged provider pull_refresh_after
        security_opt shm_size storage_opt sysctls ulimits
        umask use_api_socket userns_mode uts volumes_from
    """,
    "excluded": "blkio_config cpu_count cpu_percent credential_spec deploy gpus models runtime",
}
LIMITS = {
    "cgroup_parent": "Managed pool cgroupfs paths, up to 96 bytes and four components.",
    "tmpfs": "Only /tmp without options, limited to 16 MiB per container.",
    "cap_add": "Only NET_ADMIN, NET_BIND_SERVICE, SYS_NICE and SYS_TIME.",
    "cap_drop": "Only ALL.",
    "network_mode": "Only host and none.",
    "stdin_open": "Compose run overrides this field with --interactive and supports CLI terminal allocation. Live pipe stdin cannot be attached.",
    "tty": "Managed service terminals without restart policies. Compose run supports CLI terminal allocation.",
    "depends_on": "Optional dependencies and restart propagation are unsupported.",
    "volumes": "Up to eight mounts per container.",
    "image": "Config digest resolution uses Docker Hub or GitLab.com service images.",
    "user": "Explicit UID zero is rejected.",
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
    "copy/Transaction.zig": "ContainerArchiveInfo ContainerArchive PutContainerArchive",
    "engine/prune.zig": "BuildPrune ContainerPrune NetworkPrune",
    "images/distribution.zig": "DistributionInspect",
    "images/catalog.zig": "ImageList ImageInspect ImageTag ImageDelete ImageHistory",
    "images/archive.zig": "ImageGetAll ImageLoad",
    "images/Prune.zig": "ImagePrune",
    "volumes/Volumes.zig": "VolumeList VolumeCreate VolumeInspect VolumeDelete VolumePrune",
    "network/ComposeNetwork.zig": "NetworkCreate NetworkList NetworkInspect NetworkDelete",
}
MISSING = """NetworkConnect NetworkDisconnect ContainerUpdate ContainerAttachWebsocket
    ImageCommit ImagePush ImageSearch VolumeUpdate"""

# Only for POST /containers/create. Do not transfer these judgments to inspect.
CREATE = {
    "ContainerConfig": {
        "partial": "Image Cmd Entrypoint Env User Hostname WorkingDir Healthcheck ExposedPorts Labels StopSignal StopTimeout Tty OpenStdin AttachStdin AttachStdout AttachStderr",
        "unsupported": "Volumes",
    },
    "HostConfig": {
        "partial": """NetworkMode RestartPolicy ExtraHosts Dns DnsSearch DnsOptions Binds Mounts CapAdd CapDrop SecurityOpt
            ReadonlyRootfs AutoRemove PortBindings PublishAllPorts PidMode Tmpfs Memory NanoCpus PidsLimit Annotations BlkioWeight CgroupParent""",
        "excluded": """CpuCount CpuPercent IOMaximumBandwidth IOMaximumIOps Runtime
            BlkioWeightDevice BlkioDeviceReadBps BlkioDeviceReadIOps BlkioDeviceWriteBps BlkioDeviceWriteIOps""",
        "unsupported": """Privileged GroupAdd Devices DeviceRequests DeviceCgroupRules
            Sysctls VolumesFrom""",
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
                  labels matrix name network no-cache output platforms pull secret ssh tags target attest""",
    "unsupported": """annotations call description entitlements extra-hosts no-cache-filter
                      policy resources shm-size ulimits""",
}

# Schema definition paths. Count each declared property once, including
# properties inside arrays and mapping values. Unreviewed keys get no credit.
NESTED = {
    "container_spec.networks": "aliases ipv4_address",
    "container_spec.volumes": "type source target read_only bind volume",
    "container_spec.volumes.bind": "create_host_path",
    "container_spec.volumes.volume": "nocopy",
    "service.extends": "service file",
    "healthcheck": "disable interval retries test timeout start_period start_interval",
    "development": "watch",
    "development.watch": "ignore include path action target exec initial_sync",
    "network": "name driver ipam external",
    "network.ipam": "driver config",
    "network.ipam.config": "subnet gateway",
    "secret": "file environment name",
    "service_config_or_secret": "source target uid gid mode",
    "include": "path",
    "env_file": "path required",
    "workload_spec.build": """context dockerfile dockerfile_inline target args labels
                             additional_contexts tags platforms network no_cache pull secrets sbom provenance ssh""",
    "workload_spec.depends_on": "condition",
    "workload_spec.ports": "target published protocol host_ip",
}
