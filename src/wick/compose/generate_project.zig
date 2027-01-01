// Compose v5.8.1 alpha generate and Engine API v1.52 ContainerInspect.
// internal/projectloader/generate.go extractComposeConfiguration and cleanDockerPreviousLabels.
// Only inspect explicitly selected containers, never pull in unrelated env.
const std = @import("std");
const wire = @import("wire.zig");
const Engine = @import("execute.zig").Engine;
const Str = []const u8;
const A = std.mem.Allocator;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const eq = std.mem.eql;

pub fn parse(a: A, args: []const [:0]const u8, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Options {
    var scanner = @import("../compat/parser.zig").Compose.init(.@"alpha generate", args).reportTo(diagnostic);
    var result = Options{};
    while (try scanner.next()) |token| {
        const value = token.value;
        const flag = token.id orelse {
            if (value.len == 0 or result.targets.count() == wire.slots) return error.Usage;
            try result.targets.put(a, value, .null);
            continue;
        };
        switch (flag) {
            .name => result.name = value,
            .format => result.yaml = if (eq(u8, value, "yaml")) true else if (eq(u8, value, "json")) false else return error.UnsupportedFormat,
            .@"project-dir" => result.directory = value,
            .@"dry-run" => {},
            else => return error.NotYetSupported,
        }
    }
    if (result.targets.count() == 0) return error.Usage;
    return result;
}

pub const Options = struct {
    targets: Map = .empty,
    name: ?Str = null,
    yaml: bool = true,
    directory: ?Str = null,

    pub fn run(self: Options, a: A, env: std.process.Environ, host: Str, out: *std.Io.Writer) !void {
        const engine = try a.create(Engine);
        const socket = if (env.getPosix("DOCKER_HOST") == null) try @import("../runtime/local.zig").manage(a, env, .start) else host;
        try engine.init(socket, env);
        const snapshot = try engine.read(a, wire.route);
        var project = Project{ .a = a };
        if (self.directory) |dir| {
            const cwd = try std.process.currentPathAlloc(std.Io.Threaded.global_single_threaded.io(), a);
            project.directory = try std.fs.path.resolveAlloc(a, &.{ cwd, dir });
        }
        // Resolve peers before inspection so argument order cannot affect joins.
        var selected: std.StringArrayHashMapUnmanaged(wire.Container) = .empty;
        for (self.targets.keys()) |target| {
            const record = try find(snapshot.containers, target);
            try selected.put(a, record.id, record);
            if (record.owner) |native| {
                if (native.one_off_service == null) try project.regular.put(a, native.service, .null);
            }
            if (record.owner orelse record.external) |owner| {
                if (owner.number != 1 or owner.one_off_service != null) continue;
                try project.peers.put(a, record.id, .{ .string = owner.service });
            } else try project.peers.put(a, record.id, .{ .string = record.name });
        }
        for (selected.values()) |record| {
            const route = try std.fmt.allocPrint(a, "/containers/{s}/json", .{record.id});
            const bytes = try engine.response.request(engine.path, "GET", route, 200);
            const info = try std.json.parseFromSliceLeaky(Inspect, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
            if (!eq(u8, info.Id, record.id)) return error.InvalidSnapshot;
            try project.add(record, info);
        }
        var result = try project.output(self.name);
        var vars = @import("Variables.zig"){ .arena = a };
        try vars.transform(&result, true);
        try @import("cli.zig").writeConfig(a, result, "", self.yaml, out);
    }
};

fn find(records: []const wire.Container, target: Str) !wire.Container {
    var found: ?wire.Container = null;
    for (records) |record| {
        if (!eq(u8, record.name, target) and !std.mem.startsWith(u8, record.id, target)) continue;
        if (found != null) return error.AmbiguousService;
        found = record;
    }
    return found orelse error.UnknownContainer;
}

const mount_api = @import("../container/mount.zig");
const Restart = @import("../container/restart.zig");
const Storage = struct {
    Type: Str,
    Target: Str,
    ImageOptions: ?struct { Subpath: Str = "" } = null,
    VolumeOptions: ?struct { Subpath: Str = "", NoCopy: bool = false } = null,
};

const Inspect = struct {
    Id: Str,
    Config: struct {
        Image: Str,
        Healthcheck: ?@import("../container/health.zig").Config = null,
        Labels: Value = .null,
        Cmd: Value = .null,
        Entrypoint: Value = .null,
        Env: ?[]const Str = null,
        WorkingDir: Str = "",
        ExposedPorts: ?Value = null,
        StopSignal: Str = "",
        StopTimeout: ?u8 = null,
        Hostname: Str = "",
        Domainname: Str = "",
        User: Str = "",
        Tty: bool = false,
        OpenStdin: bool = false,
    },
    NetworkSettings: ?struct { Networks: Value = .null } = null,
    HostConfig: struct {
        ReadonlyRootfs: bool = false,
        NetworkMode: Str = "",
        PidMode: Str = "",
        IpcMode: Str = "",
        PortBindings: ?Value = null,
        Mounts: ?[]const Storage = null,
        Tmpfs: ?Value = null,
        Init: ?bool = null,
        RestartPolicy: ?Restart.Wire = null,
        LogConfig: ?@import("../container/LogConfig.zig").Wire = null,
        CapDrop: ?Value = null,
        GroupAdd: ?Value = null,
        SecurityOpt: ?Value = null,
        Sysctls: ?Value = null,
        Annotations: ?Value = null,
        Dns: ?Value = null,
        DnsOptions: ?Value = null,
        DnsSearch: ?Value = null,
        ExtraHosts: ?Value = null,
        PidsLimit: i64 = 0,
        Memory: i64 = 0,
        MemorySwap: i64 = 0,
        MemoryReservation: i64 = 0,
        CpuShares: i64 = 0,
        CpuPeriod: i64 = 0,
        CpuQuota: i64 = 0,
        OomScoreAdj: i64 = 0,
        NanoCpus: i64 = 0,
        CpusetCpus: Str = "",
        CgroupnsMode: Str = "",
        CgroupParent: Str = "",
        Ulimits: ?[]const @import("../container/ProcessLimits.zig").Rule = null,
        Umask: ?u9 = null,
        StorageOpt: ?Value = null,
        ShmSize: u64 = 0,
    },
    Mounts: []const struct { Type: Str, Source: Str, Name: Str = "", Destination: Str, RW: bool } = &.{},
};

const Project = struct {
    a: A,
    name: ?Str = null,
    directory: ?Str = null,
    peers: Map = .empty,
    regular: Map = .empty,
    services: Map = .empty,
    volumes: Map = .empty,
    networks: Map = .empty,
    secrets: Map = .empty,

    fn output(self: Project, override: ?Str) !Value {
        const model = @import("model.zig");
        // Only selected, native services can supply recovered edges. Unrelated
        // standalone containers do not consume the project's graph budget.
        for (self.regular.keys(), self.regular.values()) |key, *item| {
            item.* = self.services.get(key) orelse return error.InvalidSnapshot;
        }
        if (self.regular.count() > model.services_max) return error.TooManyServices;
        _ = try model.order(self.regular);
        var project: Map = .empty;
        try project.put(self.a, "name", .{ .string = override orelse self.name orelse "" });
        try project.put(self.a, "services", .{ .object = self.services });
        if (self.networks.count() != 0) try project.put(self.a, "networks", .{ .object = self.networks });
        if (self.secrets.count() != 0) try project.put(self.a, "secrets", .{ .object = self.secrets });
        if (self.volumes.count() != 0) try project.put(self.a, "volumes", .{ .object = self.volumes });
        return .{ .object = project };
    }

    fn add(self: *Project, record: wire.Container, info: Inspect) !void {
        const a = self.a;
        const owner = record.owner orelse record.external;
        const key = if (owner) |o| o.one_off_service orelse o.service else record.name;
        if (owner) |o| {
            if (self.name) |name| if (!eq(u8, name, o.project)) return error.AmbiguousService;
            self.name = o.project;
        }
        var service: Map = .empty;
        const config = info.Config;
        try self.identity(&service, owner, info);
        try service.put(a, "image", .{ .string = config.Image });
        try service.put(a, "command", config.Cmd);
        try service.put(a, "entrypoint", config.Entrypoint);
        if (config.WorkingDir.len != 0) try service.put(a, "working_dir", .{ .string = config.WorkingDir });
        if (config.User.len != 0) try service.put(a, "user", .{ .string = config.User });
        if (config.Tty) try service.put(a, "tty", .{ .bool = true });
        if (config.OpenStdin) try service.put(a, "stdin_open", .{ .bool = true });
        if (info.HostConfig.ReadonlyRootfs) try service.put(a, "read_only", .{ .bool = true });
        try self.namespaces(&service, key, info);
        var env: Map = .empty;
        for (config.Env orelse &.{}) |entry| {
            const split = std.mem.findScalar(u8, entry, '=') orelse return error.InvalidEnvironment;
            try env.put(a, entry[0..split], .{ .string = entry[split + 1 ..] });
        }
        if (env.count() != 0) try service.put(a, "environment", .{ .object = env });
        try self.metadata(&service, info);
        try self.dependencies(&service, record, info.Config.Labels);
        try self.runtime(&service, info);
        try self.resources(&service, info);
        try self.hostSettings(&service, info);
        try self.attachments(&service, record, info);
        try self.mounts(&service, info);
        try self.portSettings(&service, record, info);
        if (self.services.getPtr(key)) |old| {
            if (service.contains("container_name")) return error.NamedServiceScale;
            const scale = old.object.fetchOrderedRemove("scale") orelse return error.AmbiguousService;
            if (!eq(u8, try std.json.Stringify.valueAlloc(a, old.*, .{}), try std.json.Stringify.valueAlloc(a, Value{ .object = service }, .{}))) return error.AmbiguousService;
            try service.put(a, "scale", .{ .integer = scale.value.integer + 1 });
        } else if (owner != null) try service.put(a, "scale", .{ .integer = 1 });
        try self.services.put(a, key, .{ .object = service });
    }

    fn identity(self: Project, service: *Map, owner: ?wire.Owner, info: Inspect) !void {
        if (owner) |o| {
            if (o.container_name) |custom| {
                try wire.validateContainerName(custom);
                if (o.number != 1) return error.NamedServiceScale;
                try service.put(self.a, "container_name", .{ .string = custom });
            }
        }
        // Engine v1.52 Config.Hostname defaults to the short container ID.
        const hostname = info.Config.Hostname;
        if (hostname.len == 0 or (info.Id.len >= 12 and eq(u8, hostname, info.Id[0..12]))) return;
        try @import("../network/extra_hosts.zig").validateHostname(hostname);
        try service.put(self.a, "hostname", .{ .string = hostname });
    }

    fn dependencies(self: Project, service: *Map, record: wire.Container, labels: Value) !void {
        const native = record.owner orelse return;
        if (native.one_off_service != null or !record.has_dependencies) return;
        const label = @import("dependency_label.zig");
        if (labels != .object) return error.InvalidSnapshot;
        const value = labels.object.get(label.key) orelse return error.InvalidSnapshot;
        if (value != .string or value.string.len == 0) return error.InvalidDependencyLabel;
        var deps = try label.decode(self.a, value.string, record.optional_dependencies);
        label.retainSelected(&deps, self.regular);
        if (deps.count() != 0) try service.put(self.a, "depends_on", .{ .object = deps });
    }

    fn namespaces(self: Project, service: *Map, key: Str, info: Inspect) !void {
        const host = info.HostConfig;
        inline for (.{ "network_mode", "pid", "ipc" }, .{ host.NetworkMode, host.PidMode, host.IpcMode }) |field, mode| {
            var value = mode;
            if (std.mem.cutPrefix(u8, mode, "container:")) |id| {
                if (id.len == 0) return error.InvalidSnapshot;
                if (self.peers.get(id)) |peer| {
                    if (eq(u8, peer.string, key)) return error.AmbiguousService;
                    value = try std.fmt.allocPrint(self.a, "service:{s}", .{peer.string});
                }
            } else if (comptime eq(u8, field, "network_mode")) {
                if (!eq(u8, mode, "host") and !eq(u8, mode, "none")) value = "";
            }
            if (value.len != 0) try service.put(self.a, field, .{ .string = value });
        }
    }

    fn portSettings(self: Project, service: *Map, record: wire.Container, info: Inspect) !void {
        const a = self.a;
        // Preserve requests instead of baking transient host assignments
        // into generated YAML, so dynamic replicas can still combine.
        const requested = try @import("../network/publish.zig").parse(.{ .NetworkMode = info.HostConfig.NetworkMode, .PortBindings = info.HostConfig.PortBindings }, true);
        const bindings = if (requested.len != 0) requested.slice() else record.bindings;
        const exposed = try @import("../network/Exposed.zig").parse(info.Config.ExposedPorts, bindings);
        var private = std.json.Array.init(a);
        for (exposed.slice()) |entry| {
            if (entry.published(bindings)) continue;
            var buf: [10]u8 = undefined;
            try private.append(.{ .string = try a.dupe(u8, try entry.key(&buf)) });
        }
        if (private.items.len != 0) try service.put(a, "expose", .{ .array = private });
        if (bindings.len != 0) {
            var ports = std.json.Array.init(a);
            for (bindings) |b| {
                var buf: [11]u8 = undefined;
                const text = try std.fmt.allocPrint(a, "{s}:{s}:{d}/{s}", .{ b.address.text(), b.hostText(&buf), b.guest, @tagName(b.protocol) });
                try ports.append(.{ .string = text });
            }
            try service.put(a, "ports", .{ .array = ports });
        }
    }

    fn resources(self: Project, service: *Map, info: Inspect) !void {
        const a = self.a;
        const host = info.HostConfig;
        inline for (.{ "pids_limit", "mem_limit", "memswap_limit", "mem_reservation", "cpu_shares", "cpu_period", "cpu_quota", "oom_score_adj" }, .{ host.PidsLimit, host.Memory, host.MemorySwap, host.MemoryReservation, host.CpuShares, host.CpuPeriod, host.CpuQuota, host.OomScoreAdj }) |key, value| {
            if (value != 0) try service.put(a, key, .{ .integer = value });
        }
        inline for (.{ "cpuset", "cgroup", "cgroup_parent" }, .{ host.CpusetCpus, host.CgroupnsMode, host.CgroupParent }) |key, value| {
            if (value.len != 0) try service.put(a, key, .{ .string = value });
        }
        if (host.NanoCpus != 0) try service.put(a, "cpus", .{ .float = @as(f64, @floatFromInt(host.NanoCpus)) / std.time.ns_per_s });
        if (host.Umask) |mask| try service.put(a, "umask", .{ .string = try std.fmt.allocPrint(a, "0{o}", .{mask}) });
        if (host.Ulimits) |rules| {
            var limits: Map = .empty;
            for (rules) |rule| {
                var bounds: Map = .empty;
                try bounds.put(a, "soft", .{ .integer = rule.Soft });
                try bounds.put(a, "hard", .{ .integer = rule.Hard });
                try limits.put(a, @tagName(rule.Name), .{ .object = bounds });
            }
            if (limits.count() != 0) try service.put(a, "ulimits", .{ .object = limits });
        }
    }

    fn hostSettings(self: Project, service: *Map, info: Inspect) !void {
        const a = self.a;
        const host = info.HostConfig;
        inline for (.{ "dns", "dns_opt", "dns_search", "extra_hosts", "cap_drop", "group_add", "security_opt" }, .{ host.Dns, host.DnsOptions, host.DnsSearch, host.ExtraHosts, host.CapDrop, host.GroupAdd, host.SecurityOpt }) |key, maybe| {
            if (maybe) |list| {
                if (list != .array) return error.InvalidSnapshot;
                for (list.array.items) |item| if (item != .string) return error.InvalidSnapshot;
                if (list.array.items.len != 0) try service.put(a, key, list);
            }
        }
        inline for (.{ "annotations", "sysctls", "storage_opt" }, .{ host.Annotations, host.Sysctls, host.StorageOpt }) |key, maybe| {
            if (maybe) |options| {
                if (options != .object) return error.InvalidSnapshot;
                var sorted: Map = .empty;
                for (try @import("config_hash.zig").sortedKeys(a, options.object)) |name| {
                    const value = options.object.get(name).?;
                    if (value != .string) return error.InvalidSnapshot;
                    try sorted.put(a, name, value);
                }
                if (sorted.count() != 0) try service.put(a, key, .{ .object = sorted });
            }
        }
    }

    fn runtime(self: Project, service: *Map, info: Inspect) !void {
        const a = self.a;
        const host = info.HostConfig;
        const config = info.Config;
        if (config.Domainname.len != 0) try service.put(a, "domainname", .{ .string = config.Domainname });
        if (config.StopSignal.len != 0) try service.put(a, "stop_signal", .{ .string = config.StopSignal });
        if (config.StopTimeout) |seconds| {
            try service.put(a, "stop_grace_period", .{ .string = try std.fmt.allocPrint(a, "{d}s", .{seconds}) });
        }
        if (host.Init) |init| try service.put(a, "init", .{ .bool = init });
        if (host.RestartPolicy) |raw| {
            const policy = try Restart.fromWire(raw);
            const text = if (policy.limit == 0) @tagName(policy.mode) else try std.fmt.allocPrint(a, "on-failure:{d}", .{policy.limit});
            try service.put(a, "restart", .{ .string = text });
        }
        if (host.LogConfig) |log| {
            // ContainerInspect.LogConfig is metadata. Validate the wire shape
            // here and defer driver availability checks until launch.
            var settings: Map = .empty;
            if (log.Type.len != 0) try settings.put(a, "driver", .{ .string = log.Type });
            if (log.Config) |options| {
                if (options != .object) return error.InvalidSnapshot;
                for (options.object.values()) |value| if (value != .string) return error.InvalidSnapshot;
                if (options.object.count() != 0) try settings.put(a, "options", options);
            }
            if (settings.count() != 0) try service.put(a, "logging", .{ .object = settings });
        }
        if (host.ShmSize != 0 and host.ShmSize != @import("../container/MountLimits.zig").shm_max)
            try service.put(a, "shm_size", .{ .integer = std.math.cast(i64, host.ShmSize) orelse return error.InvalidSnapshot });
        if (host.Tmpfs) |tmp| {
            if (tmp != .object) return error.InvalidSnapshot;
            var list = std.json.Array.init(a);
            for (try @import("config_hash.zig").sortedKeys(a, tmp.object)) |target| {
                const options = tmp.object.get(target).?;
                if (options != .string) return error.InvalidSnapshot;
                const text = if (options.string.len == 0) target else try std.fmt.allocPrint(a, "{s}:{s}", .{ target, options.string });
                try list.append(.{ .string = text });
            }
            if (list.items.len != 0) try service.put(a, "tmpfs", .{ .array = list });
        }
    }

    fn metadata(self: Project, service: *Map, info: Inspect) !void {
        const a = self.a;
        const labels = info.Config.Labels;
        if (labels != .null) {
            if (labels != .object) return error.InvalidSnapshot;
            var clean: Map = .empty;
            for (try @import("config_hash.zig").sortedKeys(a, labels.object)) |key| {
                if (std.mem.startsWith(u8, key, "com.docker.compose.") or std.mem.startsWith(u8, key, "desktop.docker.io")) continue;
                const value = labels.object.get(key).?;
                if (value != .string) return error.InvalidSnapshot;
                try clean.put(a, key, value);
            }
            if (clean.count() != 0) try service.put(a, "labels", .{ .object = clean });
        }
        const probe = info.Config.Healthcheck orelse return;
        var check: Map = .empty;
        if (probe.Test) |args| {
            var list = std.json.Array.init(a);
            for (args) |arg| try list.append(.{ .string = arg });
            if (args.len != 0) try check.put(a, "test", .{ .array = list });
        }
        inline for (.{ "interval", "timeout", "start_period", "start_interval" }, .{ probe.Interval, probe.Timeout, probe.StartPeriod, probe.StartInterval }) |key, ns| {
            if (ns > std.math.maxInt(i64)) return error.InvalidHealthDuration;
            if (ns != 0) try check.put(a, key, .{ .string = try @import("duration.zig").format(a, @intCast(ns)) });
        }
        // Compose requires an explicit start_period for start_interval,
        // even when the inspected image uses the zero default.
        if (probe.StartInterval != 0 and probe.StartPeriod == 0)
            try check.put(a, "start_period", .{ .string = "0s" });
        if (probe.Retries != 0) try check.put(a, "retries", .{ .integer = probe.Retries });
        if (check.count() != 0) try service.put(a, "healthcheck", .{ .object = check });
    }

    fn attachments(self: *Project, service: *Map, record: wire.Container, info: Inspect) !void {
        if (service.contains("network_mode")) return;
        const endpoints = (info.NetworkSettings orelse return).Networks;
        if (endpoints == .null) return;
        if (endpoints != .object) return error.InvalidSnapshot;
        var attached: Map = .empty;
        for (try @import("config_hash.zig").sortedKeys(self.a, endpoints.object)) |name| {
            try wire.validateNetwork(name);
            const endpoint = endpoints.object.get(name).?;
            if (endpoint != .object) return error.InvalidSnapshot;
            var settings: Map = .empty;
            if (endpoint.object.get("Aliases")) |aliases| {
                if (aliases != .null) {
                    if (aliases != .array) return error.InvalidSnapshot;
                    var list = std.json.Array.init(self.a);
                    for (aliases.array.items) |alias| {
                        if (alias != .string) return error.InvalidSnapshot;
                        // A replica's automatic name would prevent combining replicas.
                        if (record.owner != null and eq(u8, alias.string, record.name)) continue;
                        try list.append(alias);
                    }
                    if (list.items.len != 0) try settings.put(self.a, "aliases", .{ .array = list });
                }
            }
            const key = try @import("generate_network.zig").restore(self.a, &self.networks, name, endpoint.object, &settings, record.owner);
            if (attached.contains(key)) return error.DuplicateNetworkName;
            try attached.put(self.a, key, .{ .object = settings });
        }
        if (attached.count() != 0) try service.put(self.a, "networks", .{ .object = attached });
    }

    fn secret(self: *Project, grants: *std.json.Array, path: Str, target: Str) !void {
        const key = std.fs.path.basename(target);
        const source = if (std.mem.startsWith(u8, path, "/host_mnt/")) path["/host_mnt".len..] else path;
        if (self.secrets.get(key)) |prev| {
            if (!eq(u8, prev.object.get("file").?.string, source)) return error.AmbiguousService;
        } else {
            var spec: Map = .empty;
            try spec.put(self.a, "file", .{ .string = source });
            try self.secrets.put(self.a, key, .{ .object = spec });
        }
        var grant: Map = .empty;
        try grant.put(self.a, "source", .{ .string = key });
        try grant.put(self.a, "target", .{ .string = target });
        try grants.append(.{ .object = grant });
    }

    fn storageOptions(self: Project, spec: *Map, info: Inspect, target: Str, kind: Str) !void {
        const requests = info.HostConfig.Mounts orelse return;
        if (requests.len > mount_api.limit) return error.TooManyMounts;
        for (requests) |request| {
            if (!eq(u8, target, request.Target) or !eq(u8, kind, request.Type)) continue;
            var options: Map = .empty;
            const subpath = if (eq(u8, kind, "image"))
                (request.ImageOptions orelse return).Subpath
            else blk: {
                const volume = request.VolumeOptions orelse return;
                if (volume.NoCopy) try options.put(self.a, "nocopy", .{ .bool = true });
                break :blk volume.Subpath;
            };
            if (subpath.len != 0) {
                try mount_api.validateSubpath(subpath);
                try options.put(self.a, "subpath", .{ .string = subpath });
            }
            if (options.count() != 0) try spec.put(self.a, kind, .{ .object = options });
            return;
        }
    }

    fn mounts(self: *Project, service: *Map, info: Inspect) !void {
        var items = std.json.Array.init(self.a);
        var grants = std.json.Array.init(self.a);
        for (info.Mounts) |mount| {
            var source = mount.Source;
            if (eq(u8, mount.Type, "volume")) {
                source = mount.Name;
                if (mount_api.anonymousName(source)) {
                    source = "";
                } else {
                    if (!mount_api.validName(source)) return error.InvalidVolumeName;
                    var volume: Map = .empty;
                    try volume.put(self.a, "external", .{ .bool = true });
                    try self.volumes.put(self.a, source, .{ .object = volume });
                }
            } else if (eq(u8, mount.Type, "bind")) {
                if (std.mem.startsWith(u8, mount.Destination, "/run/secrets/") and mount.Destination.len > "/run/secrets/".len) {
                    try self.secret(&grants, source, mount.Destination);
                    continue;
                }
                if (self.directory) |dir| {
                    const relative = try std.fs.path.relativeAlloc(self.a, dir, null, dir, source);
                    source = try std.fmt.allocPrint(self.a, "./{s}", .{relative});
                }
            } else if (eq(u8, mount.Type, "image")) {
                if (mount.RW) return error.InvalidImageMount;
                _ = try @import("../images/reference.zig").Ref.parseName(source);
            } else return error.UnsupportedMount;
            var spec: Map = .empty;
            try spec.put(self.a, "type", .{ .string = mount.Type });
            if (source.len != 0) try spec.put(self.a, "source", .{ .string = source });
            if (!eq(u8, mount.Type, "bind")) try self.storageOptions(&spec, info, mount.Destination, mount.Type);
            try spec.put(self.a, "target", .{ .string = mount.Destination });
            if (!mount.RW) try spec.put(self.a, "read_only", .{ .bool = true });
            try items.append(.{ .object = spec });
        }
        if (grants.items.len != 0) try service.put(self.a, "secrets", .{ .array = grants });
        if (items.items.len != 0) try service.put(self.a, "volumes", .{ .array = items });
    }
};
