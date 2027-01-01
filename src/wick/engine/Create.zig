// Docker Engine API v1.52 ContainerCreate. This request owns the candidate
// until commit. A deferred image preparation retains only its reservation.
// The session replays validation against current pool state on completion.
const std = @import("std");
const Create = @This();
const Server = @import("../server.zig");
const Detached = @import("Detached.zig");
const compose = @import("../compose/wire.zig");
const mounts = @import("../container/mount.zig");
const publish = @import("../network/publish.zig");
const Fixture = Server.Fixture;
const slots = Server.slots;
const Progress = enum { proceed, replied, deferred };

slot: *Server,
fd: i32,
value: *const Config,
image_run: bool,
fixture: ?Fixture,
connected: bool,
peer: ?Detached.PidPeer = null,
host_pid: bool = false,
external: bool = false,
joined: ?@import("../network/ComposeNetwork.zig") = null,
private: bool = false,
online: bool = false,
bindings: publish.Set = .{},
expected_manifest: ?@import("../images/image.zig").Digest = null,
selected: mounts.List = .{},
mount_tags: [mounts.limit][10]u8 = @splat(@splat(0)),
monitored: bool = false,
observer: bool = false,
secret_conflict: ?[]const u8 = null,
plan: mounts.Plan = .empty,
service_name: []const u8 = "",
detached: Detached = .{},

const Config = struct {
    Image: []const u8,
    ExposedPorts: ?std.json.Value = null,
    Tty: bool = false,
    AttachStdout: bool = false,
    AttachStderr: bool = false,
    OpenStdin: bool = false,
    AttachStdin: bool = false,
    User: []const u8 = "",
    Hostname: []const u8 = "",
    Domainname: []const u8 = "",
    WorkingDir: []const u8 = "",
    Cmd: ?[]const []const u8 = null,
    Env: ?[]const []const u8 = null,
    Entrypoint: ?[]const []const u8 = null,
    StopTimeout: ?i64 = null,
    StopSignal: ?[]const u8 = null,
    Healthcheck: ?@import("../container/health.zig").Config = null,
    WickBridgeOutput: bool = false,
    WickConfigs: []const @import("../container/ConfigFile.zig") = &.{},
    WickSecrets: ?[]const u8 = null,
    NetworkingConfig: ?std.json.Value = null,
    WickMacAddresses: []const []const u8 = &.{},
    WickGatewayLane: ?u3 = null,
    WickGatewayPriorities: ?[8]i64 = null,
    WickLinkLocal: ?@import("../network/LinkLocal.zig") = null,
    WickInterfaces: []const []const u8 = &.{},
    WickNetworkAliases: []const []const u8 = &.{},
    WickDisableServiceAlias: bool = false,
    WickPortHints: ?publish.Hints = null,
    WickVIP: u16 = 0,
    WickCompose: ?compose.Owner = null,
    WickProjectSource: ?compose.ProjectSource = null,
    WickBindingDefaults: ?@import("../network/publish.zig").Defaults = null,
    WickNetworkLabels: ?@import("../network/NetworkLabels.zig").Wire = null,
    WickAuxAddresses: ?@import("../network/Auxiliary.zig").Wire = null,
    WickDependsOn: ?[]const u8 = null,
    WickOptionalDependencies: ?@import("../compose/dependency_label.zig").Mask = null,
    Labels: ?std.json.Value = null,
    HostConfig: @import("../container/mount.zig").HostConfig,
    Volumes: ?std.json.Value = null,
};

pub fn handle(self: *Server, fd: i32, request: Server.Request) !void {
    if (self.staged) return error.StagingBusy;
    if (self.image_stage != null and self.atLimit()) return error.RunLimit;
    const config = try std.json.parseFromSlice(
        Config,
        std.heap.page_allocator,
        request.body,
        .{ .ignore_unknown_fields = true },
    );
    defer config.deinit();
    const value = &config.value;
    const streaming = self.primary().streams;
    if (!streaming and self.pool != null and value.OpenStdin)
        return error.UnsupportedStdin;
    const connected = std.mem.eql(u8, value.HostConfig.NetworkMode, "wick-local");
    const args = value.Cmd orelse &.{};
    const fixture = if (args.len == 1 and self.allow_commands)
        std.meta.stringToEnum(Fixture, args[0])
    else
        null;
    // Engine API v1.52 ContainerCreate returns 404 for a missing local image.
    const image_run = !std.mem.eql(u8, value.Image, "wick-fixture:latest");
    if (self.serving() and !image_run) return error.UnsupportedFixture;

    var create = Create{
        .slot = self,
        .fd = fd,
        .value = value,
        .image_run = image_run,
        .fixture = fixture,
        .connected = connected,
    };
    defer create.detached.clearMetadata();
    if (try create.authorize() != .proceed) return;
    if (try create.network() != .proceed) return;
    if (create.detached.limits.parent != null and self.pool == null)
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"cgroup parent requires a managed pool\"}");
    try create.mountsPlan();
    if (try create.metadata(request.path) != .proceed) return;
    if (try create.endpoints() != .proceed) return;

    const next = if (self.pool != null)
        slots.id(self.index)
    else if (self.number == '9') '1' else self.number + 1;
    try self.assignId(next);
    try create.saveNames();
    if (image_run) {
        try create.pinImages();
        if (try create.prepareImage() != .proceed) return;
        if (try create.stage(config.arena.allocator()) != .proceed) return;
    }
    try create.commit(next);
}

fn reject(fd: i32, status: []const u8, body: []const u8) !Progress {
    try Server.respond(fd, status, body);
    return .replied;
}

fn authorizeIpc(ctx: *Create, security: *mounts.HostConfig, shared_pid: bool) !void {
    const mode = security.IpcMode;
    ctx.detached.explicit_private_ipc = std.mem.eql(u8, mode, "private");
    if (ctx.detached.explicit_private_ipc or mode.len == 0) return;
    if (!ctx.image_run or ctx.slot.pool == null or ctx.value.WickCompose == null) return error.UnsupportedNamespace;
    if (shared_pid and !std.mem.eql(u8, mode, ctx.value.HostConfig.PidMode)) return error.UnsupportedNamespace;
    if (std.mem.startsWith(u8, security.NetworkMode, "container:") and
        !std.mem.eql(u8, mode, security.NetworkMode)) return error.UnsupportedNamespace;
    if (std.mem.eql(u8, mode, "shareable")) {
        ctx.detached.ipc_shareable = true;
    } else {
        const target = std.mem.cutPrefix(u8, mode, "container:") orelse return error.UnsupportedNamespace;
        if ((security.ShmSize orelse 0) != 0) return error.ConflictingSharedMemory;
        const peer = try ctx.slot.ipcPeer(ctx.value.WickCompose, target);
        ctx.detached.ipc_peer = peer;
        ctx.detached.mount_limits.shm = ctx.slot.pool.?.all()[peer.index].detached.mount_limits.shm;
    }
    security.IpcMode = "";
}

fn authorize(ctx: *Create) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const image_run = ctx.image_run;
    _ = try @import("../container/health.zig").Config.effective(null, value.Healthcheck);
    if (value.StopTimeout) |seconds| {
        if (seconds < 0 or seconds > @import("../transport/protocol.zig").grace_max_s)
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"unsupported stop timeout\"}");
        ctx.detached.stop_timeout = @intCast(seconds);
    }
    if (value.HostConfig.LogConfig) |wire| {
        ctx.detached.logs.config = @import("../container/LogConfig.zig").parse(wire) catch
            return try reject(ctx.fd, "400 Bad Request", "{\"message\":\"invalid or unsupported log configuration\"}");
    }
    var security = value.HostConfig;
    var peer: ?Detached.PidPeer = null;
    const host_pid = std.mem.eql(u8, security.PidMode, "host");
    if (host_pid) {
        const project = if (value.WickCompose) |owner| owner.project else null;
        if (!image_run or self.pool == null or !compose.hostPidAllowed(self.primary().host_pid, project))
            return reject(ctx.fd, "403 Forbidden", "{\"message\":\"guest host PID namespace not granted\"}");
        security.PidMode = "";
    } else if (std.mem.cutPrefix(u8, security.PidMode, "container:")) |target| {
        peer = try self.pidPeer(value.WickCompose, target);
        security.PidMode = "";
    }
    try ctx.authorizeIpc(&security, host_pid or peer != null);
    if (security.Init orelse false) {
        if (!image_run or self.pool == null or host_pid or peer != null)
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"init requires a private managed container\"}");
    }
    ctx.detached.container_init = security.Init;
    if (security.Sysctls) |map| {
        if (map != .object or (map.object.count() != 0 and (!image_run or self.pool == null or std.mem.eql(u8, security.NetworkMode, "host"))))
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"sysctls require a private managed network namespace\"}");
        ctx.detached.sysctls = @import("../container/Sysctls.zig").parse(map) catch
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"unsupported network sysctl or value\"}");
        security.Sysctls = null;
    }
    if (security.GroupAdd) |groups| {
        if (groups.len != 0 and (!image_run or self.pool == null or host_pid or peer != null))
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"additional groups require a private managed container\"}");
        ctx.detached.group_add = @import("../container/identity.zig").GroupNames.parse(groups) catch
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"invalid supplementary groups\"}");
        security.GroupAdd = null;
    }
    if (!@import("../container/policy.zig").accepts(security, value.User, image_run)) {
        const message = "{\"message\":\"unsupported container security options\"}";
        return reject(ctx.fd, "400 Bad Request", message);
    }
    const caps = try @import("../container/capabilities.zig").parse(security.CapAdd orelse &.{});
    if (caps.mask != 0 and (self.pool == null or host_pid or peer != null))
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"capabilities require a managed container with a private PID namespace\"}");
    ctx.detached.dropped = try @import("../container/capabilities.zig").Drops.parse(security.CapDrop orelse &.{});
    if (ctx.detached.dropped.low() & caps.mask != 0)
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"conflicting capability addition and drop\"}");
    ctx.detached.added = caps;
    if (image_run and self.image_stage == null) {
        return reject(ctx.fd, "404 Not Found", "{\"message\":\"No such image\"}");
    }
    ctx.peer = peer;
    ctx.host_pid = host_pid;
    return .proceed;
}

fn hostMode(ctx: *Create, net: []const u8) !?Progress {
    const self = ctx.slot;
    const image_run = ctx.image_run;
    if (std.mem.eql(u8, net, "host")) {
        if (!image_run or self.pool == null or self.nat == null)
            return try reject(ctx.fd, "400 Bad Request", "{\"message\":\"host networking requires a managed VM\"}");
        if (ctx.detached.added.mask & (1 << std.os.linux.CAP.NET_ADMIN) != 0)
            return try reject(ctx.fd, "400 Bad Request", "{\"message\":\"NET_ADMIN requires a private network namespace\"}");
        ctx.detached.host_network = true;
    }
    return null;
}

fn hasVolumes(ctx: *Create) bool {
    const volumes = ctx.value.Volumes orelse return false;
    return volumes != .object or volumes.object.count() != 0;
}

fn resourceLimits(ctx: *Create) !?Progress {
    const value = ctx.value;
    ctx.detached.limits = @import("../container/Limits.zig").parse(value.HostConfig) catch {
        const message = "{\"message\":\"invalid or unsupported limits\"}";
        return try reject(ctx.fd, "400 Bad Request", message);
    };
    const cpuset = value.HostConfig.CpusetCpus;
    ctx.detached.cpuset_len = @intCast(cpuset.len);
    @memcpy(ctx.detached.cpuset[0..cpuset.len], cpuset);
    ctx.detached.process_limits = @import("../container/ProcessLimits.zig").parse(
        value.HostConfig.Ulimits orelse &.{},
        value.HostConfig.Umask,
    ) catch return try reject(ctx.fd, "400 Bad Request", "{\"message\":\"invalid process limits\"}");
    if (!ctx.image_run and (ctx.detached.limits.enabled() or ctx.detached.process_limits.enabled())) return error.UnsupportedLimits;
    return null;
}

fn selectedBridge(ctx: *const Create) *const @import("../network/ComposeNetwork.zig") {
    if (ctx.joined) |*bridge| return bridge;
    return &ctx.slot.pool.?.bridge;
}

fn internalOnly(ctx: *Create, net: []const u8) !bool {
    if (ctx.value.WickCompose) |owner| {
        try owner.validateMode(net, ctx.value.WickVIP);
        if (!owner.internalOnly()) return false;
    } else {
        const pool = ctx.slot.pool orelse return false;
        if (!ctx.image_run or pool.bridge.length != 0) return false;
        for ([_][]const u8{ "", "default", "none", "host", "wick", "wick-local", "bridge" }) |mode| {
            if (std.mem.eql(u8, net, mode)) return false;
        }
        ctx.joined = try @import("../network/ComposeNetwork.zig").joinNative(pool, net, &ctx.detached.identity);
        if (ctx.joined == null or !ctx.joined.?.internal) return false;
    }
    if (ctx.detached.added.mask & (1 << std.os.linux.CAP.NET_ADMIN) != 0)
        return error.InvalidCapabilities;
    return true;
}

fn standardMode(ctx: *Create, net: []const u8) !bool {
    const value = ctx.value;
    const self = ctx.slot;
    const image_run = ctx.image_run;
    if (std.mem.cutPrefix(u8, net, "container:")) |target| {
        if (!image_run or ctx.host_pid or value.HostConfig.Sysctls != null or
            ctx.detached.added.mask & (1 << std.os.linux.CAP.NET_ADMIN) != 0) return error.InvalidNetworkName;
        if (ctx.peer != null and !std.mem.eql(u8, net, value.HostConfig.PidMode)) return error.UnsupportedNamespace;
        const peer = try self.networkPeer(value.WickCompose, target);
        if (ctx.detached.ipc_peer) |ipc| {
            if (ipc.index != peer.index or !std.mem.eql(u8, &ipc.id, &peer.id)) return error.UnsupportedNamespace;
        }
        ctx.detached.network_peer = peer;
    }
    return ctx.detached.network_peer != null or ctx.detached.host_network or std.mem.eql(u8, net, "none") or
        (image_run and (net.len == 0 or std.mem.eql(u8, net, "default")));
}

fn network(ctx: *Create) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const image_run = ctx.image_run;
    const args = value.Cmd orelse &.{};
    const has_volumes = ctx.hasVolumes();
    const net = value.HostConfig.NetworkMode;
    if (try hostMode(ctx, net)) |reply| return reply;
    const standard = try ctx.standardMode(net);
    const internal_only = try ctx.internalOnly(net);
    const managed = self.pool != null and self.pool.?.bridge.length != 0;
    const external = ctx.joined != null or (managed and self.pool.?.bridge.matches(net));
    if (external and !image_run) return error.InvalidNetworkName;
    if (external and value.WickCompose != null) {
        const bridge = &self.pool.?.bridge;
        var buffer: [compose.network_max]u8 = undefined;
        if (!bridge.shared() or !std.mem.eql(u8, bridge.name(), value.WickCompose.?.networkName(&buffer)))
            return error.InvalidNetworkName;
    }
    if (managed and std.mem.eql(u8, net, "wick"))
        return reject(ctx.fd, "409 Conflict", "{\"message\":\"a named bridge is already reserved\"}");
    const private = external or (self.pool != null and image_run and std.mem.eql(u8, net, "wick"));
    if ((!standard and !ctx.connected and !private) or has_volumes or (value.Tty and !self.primary().streams) or
        (!image_run and args.len != 0 and ctx.fixture == null))
    {
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"unsupported fixture config\"}");
    }
    const default_network = net.len == 0 or std.mem.eql(u8, net, "default");
    const publishable = if (self.pool != null) (private and !internal_only) or default_network else !std.mem.eql(u8, net, "none");
    const can_publish = self.nat != null and image_run and publishable;
    if (try ctx.resourceLimits()) |reply| return reply;
    ctx.external = external;
    if (try ctx.resolvePorts(can_publish) != .proceed) return .replied;
    const online = can_publish or ctx.detached.host_network;
    try ctx.validateVIP(private);
    ctx.private = private;
    ctx.online = online;
    ctx.preferPorts() catch return reject(ctx.fd, "400 Bad Request", "{\"message\":\"invalid port preference\"}");
    // Moby v25.0.0-rc.2 daemon/daemon_unix.go checks controller availability
    // before the weight range. The pinned guest lacks BFQ and IOCOST.
    ctx.detached.blkio_weight_discarded = value.HostConfig.BlkioWeight != 0;
    return .proceed;
}

fn validateVIP(ctx: *const Create, private: bool) !void {
    const value = ctx.value;
    const bindings = ctx.bindings;
    if (value.WickVIP == 0) return;
    if (!private or value.WickCompose == null or bindings.contains(0)) return error.InvalidServiceVIP;
    if (bindings.len > 1 or (bindings.len == 1 and
        (bindings.entries[0].protocol != .tcp or bindings.entries[0].guest != value.WickVIP)))
        return error.InvalidServiceVIP;
}

fn resolvePorts(ctx: *Create, allowed: bool) !Progress {
    const host = ctx.value.HostConfig;
    const detached = &ctx.detached;
    const fallback = if (ctx.external) ctx.selectedBridge().binding_default else null;
    ctx.bindings = publish.parseWithDefault(host, allowed, fallback) catch
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"unsupported port mapping\"}");
    detached.exposed = @import("../network/Exposed.zig").parse(ctx.value.ExposedPorts, ctx.bindings.slice()) catch
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"invalid exposed ports\"}");
    detached.publish_all = host.PublishAllPorts;
    detached.explicit_binding_count = ctx.bindings.len;
    if (host.PublishAllPorts) {
        // Read only verified image metadata before reserving listeners.
        // Bind the later launch to this manifest so a tag change cannot
        // alter the port grants between admission and image preparation.
        const store = ctx.slot.image_store orelse return error.MissingStore;
        const digest = store.resolve(ctx.value.Image) catch |err| {
            if (err == error.FileNotFound)
                return reject(ctx.fd, "404 Not Found", "{\"message\":\"No such image\"}");
            return err;
        };
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const image = @import("../images/image.zig");
        const catalog = @import("../images/catalog.zig");
        const manifest = try catalog.manifest(store, a, digest);
        const bytes = try catalog.metadata(store, a, try image.key(manifest.config.digest));
        const config = try std.json.parseFromSliceLeaky(image.Config, a, bytes, .{
            .ignore_unknown_fields = true,
        });
        if (config.config) |defaults| try detached.exposed.inherit(defaults.ExposedPorts);
        try ctx.bindings.publishAll(&detached.exposed, allowed, fallback);
        ctx.expected_manifest = digest;
    }
    return .proceed;
}

fn preferPorts(ctx: *Create) !void {
    const hints = ctx.value.WickPortHints orelse return;
    if (ctx.value.WickCompose == null or ctx.slot.pool == null) return error.InvalidPortHint;
    try ctx.bindings.prefer(hints);
}

fn saveLinks(ctx: *Create, links: []const []const u8) !void {
    const dns = @import("../network/discovery.zig");
    if (links.len == 0) return;
    if (!ctx.image_run or !ctx.private or ctx.slot.pool == null) return error.UnsupportedLink;
    if (links.len > dns.link_max) return error.TooManyLinks;
    for (links) |link| if (!dns.validLink(link)) return error.InvalidLink;
    ctx.detached.links.bytes = try std.mem.join(std.heap.smp_allocator, "\x00", links);
}

fn resolverConfig(value: *const Config) @import("../network/resolv.zig").Config {
    var resolver = value.HostConfig.resolver();
    resolver.docker = value.WickCompose == null;
    return resolver;
}

fn saveNames(ctx: *Create) !void {
    const value = ctx.value;
    const resolver = resolverConfig(value);
    const domain = value.Domainname;
    if (value.HostConfig.Links) |links| try ctx.saveLinks(links);
    if (!ctx.image_run) {
        if (domain.len != 0 or resolver.enabled()) return error.UnsupportedFixture;
        return;
    }
    const d = &ctx.detached;
    try d.setHostname(value.Hostname, &ctx.slot.identity);
    var storage: [64]u8 = @splat(0);
    _ = try @import("../network/extra_hosts.zig").qualified(d.hostname[0..d.hostname_len], domain, &storage);
    @memcpy(d.domainname[0..domain.len], domain);
    d.domain_len = domain.len;
    var file: @import("../network/resolv.zig").File = @splat(0);
    _ = try resolver.render(ctx.private, ctx.online, &file);
    try d.dns_servers.save(resolver.servers);
    try d.dns_search.save(resolver.search);
    try d.dns_options.save(resolver.options);
}

fn mountLimits(ctx: *Create, host: *mounts.HostConfig) !bool {
    const Limits = @import("../container/MountLimits.zig");
    const limits = &ctx.detached.mount_limits;
    if (host.StorageOpt) |opts| {
        if (!ctx.image_run or ctx.slot.pool == null or !ctx.slot.primary().prepared.overlay) return error.StorageSizeUnavailable;
        limits.upper = try Limits.storage(opts);
    }
    // Moby v1.57.0 HostConfig.ShmSize is a non-pointer integer.
    // A zero from a stock client leaves the default or shared size intact.
    const bytes = host.ShmSize orelse 0;
    if (bytes != 0) {
        if (!ctx.image_run) return error.UnsupportedMount;
        limits.shm = try Limits.requested(bytes, Limits.shm_max);
    }
    return ctx.image_run and try mounts.takeTmp(host, limits);
}

fn inheritMounts(ctx: *Create, selected: *mounts.List, refs: []const []const u8) !void {
    const project = (ctx.value.WickCompose orelse return error.UnsupportedMount).project;
    const pool = ctx.slot.pool orelse return error.UnsupportedMount;
    if (!ctx.image_run or refs.len > @import("../compose/names.zig").services_max) return error.UnsupportedMount;
    var order = mounts.Inheritance{ .specs = ctx.value.HostConfig.Mounts orelse &.{} };
    if (order.specs.len > mounts.limit) return error.TooManyMounts;
    while (order.rank < refs.len) {
        order.rank += 1;
        const spec = refs[refs.len - order.rank];
        if (spec.len != 67 or spec[64] != ':') return error.UnsupportedMount;
        const ro = std.mem.eql(u8, spec[65..], "ro");
        if (!ro and !std.mem.eql(u8, spec[65..], "rw")) return error.UnsupportedMount;
        for (pool.all()) |slot| {
            if (slot == ctx.slot or slot.state == .empty or slot.warming or !std.mem.eql(u8, &slot.identity, spec[0..64])) continue;
            const owner = slot.detached.identity.get() orelse return error.MissingVolumeProvider;
            if (owner.one_off_service != null or !std.mem.eql(u8, owner.project, project)) return error.MissingVolumeProvider;
            try slot.detached.inheritMounts(selected, &order, ro, ctx.slot.project, ctx.slot.volumes);
            break;
        } else return error.MissingVolumeProvider;
    }
}

fn mountsPlan(ctx: *Create) !void {
    const self = ctx.slot;
    const value = ctx.value;
    const image_run = ctx.image_run;
    const connected = ctx.connected;
    var host = value.HostConfig;
    const private_tmp = try ctx.mountLimits(&host);
    const refs = host.VolumesFrom orelse &.{};
    host.VolumesFrom = null;
    var selected = if (image_run)
        try mounts.imageMounts(host, self.project, self.volumes)
    else
        mounts.List{};
    if (refs.len != 0) try ctx.inheritMounts(&selected, refs);
    const extra_hosts = value.HostConfig.ExtraHosts orelse &.{};
    const monitored = if (self.primary().monitor) |project|
        self.pool != null and value.WickCompose != null and std.mem.eql(u8, value.WickCompose.?.project, project)
    else
        false;
    var observer = false;
    var secret_conflict: ?[]const u8 = null;
    for (selected.slice()) |v| {
        if (v.control()) {
            if (self.pool == null or !self.primary().streams) return error.DockerControlSocketUnavailable;
            ctx.detached.control_socket = true;
        } else if (v.source == .guest) {
            if (!monitored) return error.MonitorUnavailable;
            if (v.file) observer = true;
        }
        if (host.resolver().conflicts(v.target)) return error.ConflictingMounts;
        if ((extra_hosts.len != 0 or value.Domainname.len != 0) and @import("../network/extra_hosts.zig").conflicts(v.target))
            return error.ExtraHostsMountConflict;
        if (private_tmp and ctx.detached.mount_limits.conflicts(v.target))
            return error.ConflictingMounts;
        if (@import("../container/runtime_secrets.zig").conflicts(v.target)) secret_conflict = v.target;
    }
    if (private_tmp and value.WickSecrets != null and ctx.detached.mount_limits.conflicts("/run/secrets"))
        return error.SecretMountConflict;
    try validateConfigs(ctx, &selected, private_tmp);
    if (value.WickSecrets != null and (!image_run or self.pool == null or !self.primary().runtime_secrets))
        return error.RuntimeSecretsUnavailable;
    const plan: mounts.Plan = if (selected.len != 0)
        .empty
    else
        try mounts.select(host, self.source, self.cache);
    const cwd = value.WorkingDir;
    if (cwd.len != 0 and (cwd.len > 256 or cwd[0] != '/' or
        std.mem.indexOfScalar(u8, cwd, 0) != null)) return error.InvalidWorkingDirectory;
    if (ctx.fixture) |kind| {
        const required: mounts.Plan = if (kind == .build or kind == .edits) .build else .source;
        if (plan != required or connected) return error.BadMount;
    }
    if (self.scheduled and plan == .empty) return error.BadMount;
    if (connected and (!self.network or plan != .build)) return error.UnsupportedNetwork;
    ctx.selected = selected;
    ctx.plan = plan;
    ctx.monitored = monitored;
    ctx.observer = observer;
    ctx.secret_conflict = secret_conflict;
    ctx.detached.private_tmp = private_tmp;
}

fn metadata(ctx: *Create, path: []const u8) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const host = value.HostConfig;
    const image_run = ctx.image_run;
    const private = ctx.private;
    const extra_hosts = host.ExtraHosts orelse &.{};
    const detached = &ctx.detached;
    if (image_run) try detached.setNameAndImage(path, value.Image);
    const Policy = @import("../container/restart.zig");
    detached.policy = Policy.fromWire(host.RestartPolicy orelse .{}) catch
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"invalid restart policy\"}");
    if (detached.policy.mode != .no) {
        if (self.pool == null or !image_run or host.AutoRemove)
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"restart requires a pool container without auto-remove\"}");
        for (ctx.selected.slice()) |v| {
            if (v.source.projectBind() and v.source != .live) return error.RestartNeedsLiveProject;
        }
    }
    detached.tty = value.Tty;
    detached.read_only_root = host.ReadonlyRootfs;
    detached.setMounts(ctx.selected.slice());
    detached.protectMounts(host.Mounts orelse &.{});
    if (self.primary().sharing != null) {
        for (ctx.selected.entries[0..ctx.selected.len], 0..) |*item, i| {
            if (item.source != .live) continue;
            item.name = mounts.tag(@as(usize, self.index) * mounts.limit + i, &ctx.mount_tags[i]);
            item.relative = if (item.file) std.fs.path.basename(item.relative) else "";
        }
    }
    detached.pid_peer = ctx.peer;
    detached.host_pid = ctx.host_pid;
    detached.explicit_private_pid = std.mem.eql(u8, host.PidMode, "private");
    detached.open_stdin = value.OpenStdin;
    detached.configured_streams = .{
        .stdin = value.AttachStdin,
        .stdout = value.AttachStdout,
        .stderr = value.AttachStderr,
    };
    const container_name = detached.name[0..detached.name_len];
    if (value.WickCompose) |owner| {
        if (self.pool == null or !image_run) return error.RequiresPair;
        detached.identity = try compose.Identity.init(owner, container_name);
    }
    if (value.WickCompose) |owner| {
        if (!private and owner.network.len != 0) return error.InvalidNetworkName;
    }
    if (ctx.external and (ctx.selectedBridge().shared() or ctx.selectedBridge().attachable) and container_name.len == 0) {
        var nonce: [8]u8 = undefined;
        try self.image_store.?.io.randomSecure(&nonce);
        const name = try std.fmt.bufPrint(&detached.name, "wick-{x}", .{nonce});
        detached.name_len = name.len;
    }
    if (!image_run and extra_hosts.len != 0) return error.UnsupportedFixture;
    detached.extra_hosts = try @import("../network/extra_hosts.zig").Stored.init(extra_hosts, private);
    try detached.annotations.save(host.Annotations);
    try ctx.labelSet().save(value.Labels);
    return .proceed;
}

fn labelSet(ctx: *Create) @import("../container/labels.zig").Create {
    const d = &ctx.detached;
    return .{
        .destination = &d.labels,
        .identity = &d.identity,
        .name = d.name[0..d.name_len],
        .input = ctx.value.Labels,
        .source = ctx.value.WickProjectSource,
        .deps = ctx.value.WickDependsOn,
        .optional_dependencies = ctx.value.WickOptionalDependencies,
    };
}

const ipv4 = @import("../network/ipam.zig");
fn assignment(ctx: *Create) !?ipv4.Request {
    const native = if (ctx.value.WickCompose) |owner| owner.allocation else null;
    if (ctx.external) {
        if (native != null) return error.UnsupportedIPAM;
        const bridge = ctx.selectedBridge();
        const ip = try bridge.requested(ctx.value.NetworkingConfig);
        if (bridge.subnet) |range| {
            const reserved = bridge.reservations.addresses[0..bridge.reservations.count];
            if (ip != 0 and std.mem.indexOfScalar(u32, reserved, ip) != null) return error.DuplicateIPAddress;
            return .{ .pool = range, .ip = ip, .reserved = reserved, .dynamic = bridge.reservations.dynamic };
        }
        return null;
    }
    try @import("../network/ComposeNetwork.zig").validateImplicit(ctx.value.HostConfig.NetworkMode, ctx.value.NetworkingConfig);
    if (native != null and (!ctx.private or ctx.value.WickCompose.?.layout.len != 0)) return error.UnsupportedIPAM;
    return native;
}

fn assignAddress(ctx: *Create) !void {
    const single = try ctx.assignment();
    if (single) |req| try ctx.assignLane(if (ctx.external) ctx.selectedBridge().lane else 0, req);
    if (ctx.external) {
        const bridge = ctx.selectedBridge();
        try ctx.detached.auxiliary.inherit(bridge.lane, bridge.auxiliaryView());
    }
    if (ctx.value.WickAuxAddresses != null and (ctx.external or ctx.value.WickCompose == null)) return error.InvalidAuxAddresses;
    const owner = ctx.value.WickCompose orelse return;
    for (owner.allocations, 0..) |entry, i| {
        const req = entry orelse continue;
        const lane: u3 = @intCast(i);
        if (ctx.external or !ctx.private or owner.layout.len == 0 or owner.membership & (@as(u8, 1) << lane) == 0) return error.UnsupportedIPAM;
        try ctx.assignLane(lane, req);
    }
    if (ctx.value.WickAuxAddresses) |aux| try ctx.detached.auxiliary.save(aux, &ctx.detached.endpoints, &ctx.detached.reservations);
}

fn assignLane(ctx: *Create, lane: u3, req: ipv4.Request) !void {
    if (ctx.value.WickVIP != 0 or req.reserved.len > 128) return error.UnsupportedIPAM;
    try req.pool.validate();
    for (ctx.detached.endpoints) |entry| if (entry != null and entry.?.pool.overlaps(req.pool)) return error.NetworkOverlap;
    if (req.dynamic) |range| try range.validate(req.pool);
    var used: [slots.max + 128]u32 = undefined;
    var count: usize = 0;
    for (req.reserved) |ip| {
        try req.pool.check(ip);
        used[count] = ip;
        count += 1;
    }
    const old = try ctx.slot.replacedService(&ctx.detached);
    for (ctx.slot.pool.?.all()) |slot| {
        if (slot == ctx.slot or slot == old or slot.state == .empty or !slot.detached.private) continue;
        if (slot.detached.identity.membership & (@as(u8, 1) << lane) == 0) continue;
        const ep = slot.detached.endpoints[lane] orelse return error.NetworkOverlap;
        if (!std.meta.eql(ep.pool, req.pool)) return error.NetworkOverlap;
        if (ep.ip == req.ip) return error.DuplicateIPAddress;
        used[count] = ep.ip;
        count += 1;
    }
    const ip = if (req.ip != 0) req.ip else try req.pool.nextIn(req.dynamic, used[0..count]);
    try req.pool.check(ip);
    try ctx.detached.reservations[lane].save(req);
    ctx.detached.endpoints[lane] = .{ .ip = ip, .pool = req.pool };
}

fn endpoints(ctx: *Create) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const detached = &ctx.detached;
    const container_name = detached.name[0..detached.name_len];
    const bindings = ctx.bindings;
    const private = ctx.private;
    const predecessor = try self.replacedService(detached);
    if (self.pool) |pool| {
        var ports = bindings.len;
        var counted_vip = false;
        for (pool.all()) |sibling| {
            if (sibling == predecessor) continue;
            if (sibling == self or sibling.state == .empty or sibling.state == .exited) continue;
            if (sibling.sharesEndpoint(value.WickCompose, value.WickVIP, bindings)) continue;
            if (bindings.conflicts(&sibling.bindings) or (value.WickVIP != 0 and sibling.vip_port != 0))
                return reject(ctx.fd, "409 Conflict", "{\"message\":\"service endpoint in use\"}");
            if (sibling.vip_port != 0) {
                if (counted_vip) continue;
                counted_vip = true;
            }
            ports += sibling.bindings.len;
        }
        if (ports > publish.per_pool)
            return reject(ctx.fd, "409 Conflict", "{\"message\":\"too many published ports\"}");
    }
    // Compose supplies the final alias even during temporary creation.
    const canonical = if (predecessor) |old|
        old.detached.name[0..old.detached.name_len]
    else
        container_name;
    const alias = if (value.WickCompose) |owner|
        if (value.WickDisableServiceAlias) canonical else owner.service
    else if (ctx.external)
        try ctx.selectedBridge().endpointAlias(detached.labels.external == .none, value.Labels, value.NetworkingConfig, canonical)
    else
        container_name;
    const service_name = if (private) alias else "";
    const discovery = @import("../network/discovery.zig");
    const compose_endpoint = value.WickCompose != null or (ctx.external and detached.labels.external != .none);
    const usable = if (compose_endpoint) discovery.validName(service_name) else discovery.valid(service_name);
    if (private and !usable)
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"invalid private network DNS name\"}");
    @memcpy(detached.alias[0..service_name.len], service_name);
    detached.alias_len = service_name.len;
    detached.private = private;
    ctx.assignAddress() catch |err| return reject(ctx.fd, "400 Bad Request", switch (err) {
        error.AddressOutsidePool => "{\"message\":\"IPv4 address is outside the subnet or reserved\"}",
        error.DuplicateIPAddress => "{\"message\":\"IPv4 address already in use\"}",
        error.AddressPoolExhausted => "{\"message\":\"IPv4 address pool exhausted\"}",
        error.NetworkOverlap => "{\"message\":\"Incompatible bridge subnet\"}",
        else => "{\"message\":\"Invalid network endpoint or missing subnet\"}",
    });
    try ctx.storeNetworkLabels();
    try ctx.configureAliases();
    if (private) {
        detached.first_member = self.networkAdmission(detached, predecessor) catch
            return reject(ctx.fd, "409 Conflict", "{\"message\":\"network in use or alias taken\"}");
    }
    // Full IDs and the prefix printed by docker ps must never be
    // reinterpreted as a name belonging to a later container.
    if (self.serving() and Server.reservedName(detached.name[0..detached.name_len])) {
        return error.ReservedName;
    }
    ctx.service_name = service_name;
    return .proceed;
}

fn storeBindingDefaults(ctx: *Create) !void {
    const detached = &ctx.detached;
    detached.binding_defaults = @splat(null);
    if (ctx.external) {
        const bridge = ctx.selectedBridge();
        detached.binding_defaults[bridge.lane] = bridge.binding_default;
    }
    const input = ctx.value.WickBindingDefaults orelse return;
    const owner = ctx.value.WickCompose orelse return error.InvalidNetworkName;
    if (ctx.external or !ctx.private) return error.InvalidNetworkName;
    for (input, 0..) |address, index| {
        if (address == null) continue;
        if (owner.membership & (@as(u8, 1) << @intCast(index)) == 0) return error.InvalidNetworkName;
    }
    detached.binding_defaults = input;
}

fn storeNetworkLabels(ctx: *Create) !void {
    try ctx.storeBindingDefaults();
    if (ctx.value.WickNetworkLabels) |input| {
        if (ctx.external or !ctx.private) return error.InvalidNetworkLabel;
        const owner = ctx.value.WickCompose orelse return error.InvalidNetworkLabel;
        try ctx.detached.network_labels.save(owner, input);
    } else if (ctx.joined) |bridge| {
        try ctx.detached.network_labels.inherit(bridge.lane, bridge.metadata[0..bridge.metadata_len]);
    }
}

fn configureAliases(ctx: *Create) !void {
    const value = ctx.value;
    const detached = &ctx.detached;
    if (value.WickGatewayPriorities) |values| {
        const owner = value.WickCompose orelse return error.InvalidNetworkName;
        if (!ctx.private) return error.InvalidNetworkName;
        for (values, 0..) |priority, index| {
            if (priority != 0 and owner.membership & (@as(u8, 1) << @intCast(index)) == 0) return error.InvalidNetworkName;
        }
        detached.gateway_priorities = values;
    }
    if (value.WickGatewayLane) |lane| {
        const owner = value.WickCompose orelse return error.InvalidNetworkName;
        const eligible = owner.membership & ~owner.internal;
        if (!ctx.private or owner.layout.len == 0 or eligible & (@as(u8, 1) << lane) == 0) return error.InvalidNetworkName;
    }
    if (value.WickLinkLocal) |local| {
        if (value.WickCompose == null or !ctx.private) return error.InvalidLinkLocalLane;
        try local.validateNetworks(value.WickCompose.?.membership, value.WickInterfaces, detached.endpoints);
        detached.link_local = local;
    }
    if (value.WickMacAddresses.len != 0) {
        if (value.WickCompose == null or !ctx.private) return error.InvalidMacAddress;
        detached.macs = try @import("../network/interfaces.zig").addresses(value.WickMacAddresses, value.WickCompose.?.membership);
    }
    if (value.WickInterfaces.len != 0) {
        if (value.WickCompose == null or !ctx.private) return error.InvalidInterfaceName;
        try @import("../network/interfaces.zig").validate(value.WickInterfaces, value.WickCompose.?.membership, ipv4.any(detached.endpoints));
        for (value.WickInterfaces, 0..) |name, lane| @memcpy(detached.interface_names[lane][0..name.len], name);
    }
    if (value.WickNetworkAliases.len != 0) {
        if (value.WickCompose == null or !ctx.private) return error.UnsupportedAlias;
        if (value.WickNetworkAliases.len > @import("../network/discovery.zig").extra_names_max)
            return error.TooManyAliases;
        for (value.WickNetworkAliases) |name| try detached.network_aliases.appendScoped(name, value.WickCompose.?.membership);
    } else if (ctx.external and value.WickCompose == null) {
        detached.network_aliases = try ctx.selectedBridge().endpointAliases(
            value.NetworkingConfig,
            detached.labels.external != .none,
        );
    }
}

fn launchAliases(ctx: *Create, allocator: std.mem.Allocator) ![]const u8 {
    const name = ctx.detached.name[0..ctx.detached.name_len];
    const fallback = if (ctx.value.WickCompose) |owner|
        owner.container_name orelse name
    else if (ctx.detached.labels.external == .replacement)
        name[@import("../container/labels.zig").replacement_prefix..]
    else
        name;
    const dns = @import("../network/discovery.zig");
    if (!ctx.private) return "";
    const label = if (dns.validName(fallback)) fallback else if (dns.validTarget(fallback))
        try std.fmt.allocPrint(allocator, "@{s}", .{fallback})
    else
        ctx.service_name;
    const aliases = ctx.detached.network_aliases.slice();
    const public = if (aliases.len == 0) label else try std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ label, aliases });
    const links = ctx.detached.links.bytes;
    if (links.len == 0) return public;
    return std.fmt.allocPrint(allocator, "{s}\x01{s}", .{ public, links });
}

// Recheck on replay after deferred preparation. A tag moving or an
// eviction between the warm request and create must fail closed.
fn pinImages(ctx: *Create) !void {
    const slot = ctx.slot;
    var pins: @TypeOf(slot.mount_pins) = .empty;
    for (ctx.selected.entries[0..ctx.selected.len]) |*item| {
        if (item.source != .image) continue;
        const pool = slot.pool orelse return error.UnsupportedMount;
        if (!slot.primary().guest_progress or !slot.primary().prepared.overlay) return error.UnsupportedMount;
        const store = slot.image_store orelse return error.MissingStore;
        const digest = try store.resolve(item.name);
        if (!std.mem.eql(u8, item.image_base.?.manifest, &digest)) return error.ImageChanged;
        const index = try pool.selectBase(digest);
        if (!pool.bases[index].matches(digest)) return error.ImageNotPrepared;
        item.image_base.?.index = index;
        pins.set(index);
    }
    slot.mount_pins = pins;
}

fn prepareImage(ctx: *Create) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const detached = &ctx.detached;
    if (ctx.plan != .empty or ctx.connected) return error.BadMount;
    const store = self.image_store orelse return error.MissingStore;
    const dir = self.image_stage.?;
    if (self.serving()) {
        const digest = store.resolve(value.Image) catch |err| {
            if (err == error.FileNotFound)
                return reject(ctx.fd, "404 Not Found", "{\"message\":\"No such image\"}");
            return err;
        };
        if (ctx.expected_manifest) |expected| {
            if (!std.mem.eql(u8, &digest, &expected)) return error.ImageChanged;
        }
        if (self.pool) |pool| {
            if (self.preparation != null) {
                if (!self.imageBase().matches(digest)) return error.ImageChanged;
            } else {
                const catalog = &self.primary().volume_store;
                const exclusive = catalog.requiresReservation(ctx.selected.slice());
                if (!pool.admits(exclusive)) {
                    return reject(ctx.fd, "409 Conflict", "{\"message\":\"preparation busy\"}");
                }
                self.base_index = pool.selectUnpinned(digest, self.mount_pins) catch
                    return reject(ctx.fd, "409 Conflict", "{\"message\":\"all image bases pinned\"}");
                if (!self.imageBase().matches(digest)) {
                    self.preparation = .{
                        .fd = ctx.fd,
                        .digest = digest,
                        .exclusive = exclusive,
                        .name = detached.name,
                        .name_len = detached.name_len,
                    };
                    return .deferred;
                }
            }
        } else try store.prepare(dir, digest, &self.prepared);
    }
    return .proceed;
}

fn stage(ctx: *Create, a: std.mem.Allocator) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const host = value.HostConfig;
    const detached = &ctx.detached;
    const limits = detached.limits;
    const store = self.image_store.?;
    const dir = self.image_stage.?;
    // Preparation may defer this request. Decode only on the final pass.
    var pending: ?*@import("../container/runtime_secrets.zig").Packet = null;
    defer if (pending) |packet| packet.destroy();
    if (value.WickSecrets) |encoded| {
        pending = try std.heap.page_allocator.create(@import("../container/runtime_secrets.zig").Packet);
        try pending.?.decode(encoded, ctx.secret_conflict);
    }
    const primary_server = self.primary();
    const memory = primary_server.guest_bytes;
    const info: ?@import("../monitor/api.zig").Row = if (ctx.monitored and !ctx.observer) .{
        .id = &self.identity,
        .name = try std.fmt.allocPrint(a, "/{s}", .{detached.name[0..detached.name_len]}),
        .digest = try std.fmt.allocPrint(a, "sha256:{s}", .{self.imageBase().digest.?}),
        .image = value.Image,
        .labels = try @import("../monitor/metadata.zig").labels(a, value.WickCompose.?, value.Labels orelse .{ .object = .empty }),
        .memory = if (limits.memory_bytes == 0) memory else @min(memory, limits.memory_bytes),
        .pids = limits.pids orelse 0,
        .cpus = primary_server.guest_cpus,
    } else null;
    const routes = if (self.pool != null) ctx.bindings.relays(self.index, value.WickVIP != 0) else ctx.bindings;
    store.stageMounted(
        dir,
        value.Image,
        .{
            .startup = if (primary_server.inline_launch and pending == null) &pending else null,
            .monitor = info,
            .cmd = value.Cmd orelse &.{},
            .policy = detached.policy,
            // Retain only reusable pool roots. A PID joiner cannot
            // safely follow its owner into a new namespace.
            .retain_root = self.pool != null and !host.AutoRemove and detached.namespacePeer() == null and
                (!detached.project or self.project.?.shared()),
            .user = value.User,
            .resolver = resolverConfig(value),
            .domainname = value.Domainname,
            .hostname = detached.hostname[0..detached.hostname_len],
            .endpoints = detached.endpoints,
            .membership = detached.identity.membership,
            .gateway_lane = value.WickGatewayLane,
            .container_alias = try ctx.launchAliases(a),
            .stop_signal = value.StopSignal orelse "",
            .stored_signal = &detached.stop_signal,
            .stored_user = &detached.user,
            .cap_add = detached.added.mask,
            .cap_drop = detached.dropped.low(),
            .ulimits = detached.process_limits.slice(),
            .umask = detached.process_limits.mask,
            .container_init = detached.container_init orelse false,
            .sysctls = host.Sysctls,
            .link_local = value.WickLinkLocal,
            .mac_addresses = value.WickMacAddresses,
            .interfaces = value.WickInterfaces,
            .config_files = value.WickConfigs,
            .bridge_output = value.WickBridgeOutput,
            .group_add = host.GroupAdd orelse &.{},
            .allow_image_init = !value.WickBridgeOutput and self.pool != null and pending == null and !detached.dropped.all,
            .shared_pid = detached.host_pid or detached.pid_peer != null,
            .stored_command = &detached.command,
            .stored_environment = &detached.environment,
            .expected_manifest = ctx.expected_manifest,
            .stored_exposed = &detached.exposed,
            .stored_labels = ctx.labelSet(),
            .extra_hosts = host.ExtraHosts orelse &.{},
            .vip_port = value.WickVIP,
            .bindings = routes.slice(),
            .egress = ctx.online and self.pool != null,
            .probe = value.Healthcheck,
            .resolved = if (self.pool != null) &detached.probe else null,
            .env = value.Env orelse &.{},
            .tty = value.Tty,
            .entrypoint = value.Entrypoint,
            .read_only_root = detached.read_only_root,
            .private_tmp = detached.private_tmp,
            .mount_limits = detached.mount_limits,
            .clear_cmd = value.WickCompose != null and value.Cmd != null,
        },
        ctx.selected.slice(),
        limits,
        value.WorkingDir,
        ctx.service_name,
        self.index,
        if (self.serving()) self.imageBase() else null,
    ) catch |err| {
        if (err == error.FileNotFound)
            return reject(ctx.fd, "404 Not Found", "{\"message\":\"No such image\"}");
        return err;
    };
    self.inline_stage = pending != null and value.WickSecrets == null;
    self.startup = pending;
    pending = null;
    self.staged = true;
    return .proceed;
}

fn commit(ctx: *Create, next: u8) !void {
    const self = ctx.slot;
    const fd = ctx.fd;
    const value = ctx.value;
    const detached = &ctx.detached;
    const pending = self.primary().volume_store.mountProject(fd, ctx.selected.slice(), value.WickCompose != null) catch |err| {
        self.clearStage();
        return err;
    };
    self.execution = .{};
    self.detached.logs.clear();
    std.debug.assert(self.detached.labels.json.len == 0);
    std.debug.assert(self.detached.annotations.json.len == 0);
    std.debug.assert(self.detached.environment.json.len == 0);
    self.detached = detached.*;
    detached.links = .{};
    detached.dns_servers = .{};
    detached.dns_search = .{};
    detached.dns_options = .{};
    detached.extra_hosts = .{};
    detached.labels = .{};
    detached.annotations = .{};
    detached.auxiliary = .{};
    detached.network_labels = .{};
    detached.command = .{};
    detached.environment = .{};
    self.online = ctx.online;
    self.bindings = ctx.bindings;
    self.requested_bindings = ctx.bindings;
    self.vip_port = value.WickVIP;
    if (ctx.image_run) {
        const now = std.Io.Clock.real.now(self.image_store.?.io);
        self.detached.created_s = now.toSeconds();
        self.detached.created_ns = now.nanoseconds;
    }
    self.exit_code = 0;
    self.fixture = ctx.fixture;
    self.plan = ctx.plan;
    self.connected = ctx.connected;
    self.automatic = value.HostConfig.AutoRemove;
    self.number = next;
    self.state = .created;
    // Publish the response and event only once the slot holds the new
    // identity and labels. Pending mounts complete through Volumes.reply.
    if (pending) {
        self.primary().volume_store.slot_index = self.index;
    } else {
        errdefer self.cancelCreate();
        try self.created(fd);
    }
}

fn validateConfigs(ctx: *Create, selected: *const mounts.List, private_tmp: bool) !void {
    const value = ctx.value;
    if (value.WickBridgeOutput) {
        if (value.WickSecrets != null or value.HostConfig.AutoRemove or !ctx.slot.primary().volumes) return error.UnsupportedConfigs;
        if (selected.len != 0 or value.WickConfigs.len == 0 or value.WickCompose != null or
            !std.mem.eql(u8, value.HostConfig.NetworkMode, "none") or
            !std.mem.eql(u8, value.WickConfigs[0].target, "/in/compose.yaml")) return error.UnsupportedConfigs;
        for (value.WickConfigs[1..]) |entry| {
            if (!std.mem.startsWith(u8, entry.target, "/templates/")) return error.UnsupportedConfigs;
        }
    }
    if (value.WickConfigs.len != 0) {
        if (!ctx.image_run or ctx.slot.pool == null or (value.WickCompose == null and !value.WickBridgeOutput)) return error.UnsupportedConfigs;
        try @import("../container/ConfigFile.zig").validate(value.WickConfigs, selected.slice(), false);
        if (private_tmp) for (value.WickConfigs) |file| {
            if (ctx.detached.mount_limits.conflicts(file.target)) return error.ConflictingMounts;
        };
    }
}

test "Bridge input grants require an isolated transformer and fixed paths" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1', .volumes = true };
    // SAFETY: Pool.init initializes every active slot before validation.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    var files = [_]@import("../container/ConfigFile.zig"){
        .{ .target = "/in/compose.yaml", .content = "name: demo" },
        .{ .target = "/templates/test", .content = "template" },
    };
    var config = Config{
        .Image = "demo",
        .HostConfig = .{ .NetworkMode = "none" },
        .WickBridgeOutput = true,
        .WickConfigs = &files,
    };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    try validateConfigs(&ctx, &.{}, false);
    config.HostConfig.NetworkMode = "host";
    try t.expectError(error.UnsupportedConfigs, validateConfigs(&ctx, &.{}, false));
    config.HostConfig.NetworkMode = "none";
    config.WickBridgeOutput = false;
    try t.expectError(error.UnsupportedConfigs, validateConfigs(&ctx, &.{}, false));
    config.WickBridgeOutput = true;
    files[1].target = "/etc/other";
    try t.expectError(error.UnsupportedConfigs, validateConfigs(&ctx, &.{}, false));
    files[1].target = "/templates/../other";
    try t.expectError(error.InvalidConfigTarget, validateConfigs(&ctx, &.{}, false));
}

test "image mount pins the prepared manifest, rejects retags and validates subpaths" {
    const t = std.testing;
    const image = @import("../images/image.zig");
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const store = image.Store{ .io = t.io, .allocator = t.allocator, .dir = temp.dir };
    const digest: image.Digest = @splat('a');
    const ref = try image.Ref.parseName("assets:v1");
    try store.bind(ref, digest);
    var server = Server{ .listener = -1, .guest_progress = true, .image_store = store };
    // SAFETY: Pool.init fills the two active records before use.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    var spec = mounts.Mount{ .Type = "image", .Source = "assets:v1", .Target = "/assets", .ReadOnly = true, .ImageOptions = .{ .Subpath = "static", .WickManifest = &digest } };
    const config = Config{ .Image = "demo", .HostConfig = .{ .NetworkMode = "none", .Mounts = &.{spec} } };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    ctx.selected = try mounts.imageMounts(config.HostConfig, null, false);
    try t.expectError(error.ImageNotPrepared, ctx.pinImages());
    pool.bases[1].digest = digest;
    try ctx.pinImages();
    try t.expect(server.mount_pins.isSet(1));
    try t.expectEqual(1, ctx.selected.slice()[0].image_base.?.index);
    try store.bind(ref, @splat('b'));
    try t.expectError(error.ImageChanged, ctx.pinImages());
    spec.ImageOptions.?.Subpath = "../static";
    try t.expectError(error.InvalidVolumeSubpath, mounts.imageSource(spec));
    spec.ReadOnly = false;
    try t.expectError(error.UnsupportedMount, mounts.imageSource(spec));
}

test "internal-only Compose members keep the bridge without NAT" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    // Safety: Pool.init initializes the active slot. network checks only
    // whether the optional NAT pointer is present and never dereferences it.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 1);
    defer pool.deinit(t.allocator);
    var nat: Server.Nat = undefined;
    server.nat = &nat;
    defer server.nat = null;
    var config = Config{
        .Image = "demo",
        .HostConfig = .{ .NetworkMode = "wick" },
        .WickCompose = .{ .project = "demo", .service = "db", .hash = &@as([64]u8, @splat('a')), .internal = 1 },
    };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    try t.expectEqual(Progress.proceed, try ctx.network());
    try t.expect(ctx.private and !ctx.online);
    try ctx.detached.added.add("NET_ADMIN");
    try t.expectError(error.InvalidCapabilities, ctx.network());
    config.WickCompose.?.internal = 0;
    try t.expectEqual(Progress.proceed, try ctx.network());
    try t.expect(ctx.private and ctx.online);
}

test "a service gateway must be an attached non-internal bridge" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    var config = Config{
        .Image = "alpine",
        .HostConfig = .{ .NetworkMode = "wick" },
        .WickGatewayLane = 1,
        .WickCompose = .{
            .project = "demo",
            .service = "web",
            .hash = &@as([64]u8, @splat('a')),
            .network = "a",
            .layout = "a,b,c",
            .membership = 3,
            .internal = 2,
        },
    };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false, .private = true };
    try t.expectError(error.InvalidNetworkName, ctx.configureAliases());
    config.WickCompose.?.internal = 0;
    try ctx.configureAliases();
    config.WickGatewayLane = 2;
    try t.expectError(error.InvalidNetworkName, ctx.configureAliases());
    config.WickCompose = null;
    try t.expectError(error.InvalidNetworkName, ctx.configureAliases());
}

test "manual join selects one attachable bridge without inheriting Compose ownership" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    // Safety: init populates every active slot before network admission.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    const member = pool.records[1];
    member.state = .running;
    member.detached.private = true;
    member.detached.identity = try compose.Identity.init(.{
        .project = "demo",
        .service = "web",
        .hash = &@as([64]u8, @splat('a')),
        .network = "demo_front",
        .layout = "demo_front,demo_data",
        .membership = 3,
        .attachable = 2,
        .internal = 2,
    }, "demo-web-1");
    const subnet = try ipv4.Pool.init("172.28.0.0/24", null);
    member.detached.endpoints[1] = .{ .pool = subnet, .ip = subnet.network + 2 };
    try member.detached.reservations[1].save(.{ .pool = subnet, .reserved = &.{subnet.network + 3} });
    var config = Config{ .Image = "alpine", .HostConfig = .{ .NetworkMode = "demo_front" } };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    defer ctx.detached.clearMetadata();
    try t.expectError(error.UnsupportedEndpoint, ctx.network());
    config.HostConfig.NetworkMode = "demo_data";
    try t.expectEqual(Progress.proceed, try ctx.network());
    try t.expect(ctx.private and !ctx.online);
    try t.expectEqual(Progress.proceed, try ctx.metadata("/containers/create?name=helper"));
    try t.expectEqual(Progress.proceed, try ctx.endpoints());
    try t.expect(ctx.detached.identity.get() == null);
    const joined = ctx.detached.identity.networkOwner().?;
    try t.expectEqual(2, joined.membership);
    try t.expect(ctx.detached.endpoints[0] == null);
    try t.expectEqual(subnet.network + 4, ctx.detached.endpoints[1].?.ip);
    try t.expect(joined.internalOnly());
    try t.expectEqualStrings("demo_data", joined.network);
    const id = ctx.joined.?.id;
    var identity = compose.Identity{};
    const bridge = @import("../network/ComposeNetwork.zig");
    try t.expect((try bridge.joinNative(&pool, id[0..12], &identity)) != null);
    try t.expect(identity.joined);
    member.state = .empty;
    try t.expect((try bridge.joinNative(&pool, "demo_data", &identity)) == null);
}

test "manual joins preserve native dynamic ranges and reserved addresses" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    // Safety: init populates both records before lookup.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    const member = pool.records[1];
    member.state = .running;
    member.detached.private = true;
    member.detached.identity = try compose.Identity.init(.{
        .project = "demo",
        .service = "web",
        .hash = &@as([64]u8, @splat('a')),
        .attachable = 1,
    }, "demo-web-1");
    const subnet = try ipv4.Pool.init("172.28.0.0/24", null);
    member.detached.endpoints[0] = .{ .pool = subnet, .ip = try ipv4.parse("172.28.0.65") };
    try member.detached.reservations[0].save(.{
        .pool = subnet,
        .dynamic = try ipv4.Range.init(subnet, "172.28.0.64/26"),
        .reserved = &.{try ipv4.parse("172.28.0.64")},
    });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const aux = @import("../network/Auxiliary.zig");
    var entries: aux.Wire = @splat(null);
    entries[0] = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"router":"172.28.0.64"}
    , .{});
    try member.detached.auxiliary.save(entries, &member.detached.endpoints, &member.detached.reservations);
    defer member.detached.auxiliary.clear();
    var config = Config{ .Image = "alpine", .HostConfig = .{ .NetworkMode = "demo_default" } };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    try t.expectEqual(Progress.proceed, try ctx.network());
    try ctx.assignAddress();
    defer ctx.detached.auxiliary.clear();
    member.detached.auxiliary.clear();
    try t.expectEqualStrings("{\"router\":\"172.28.0.64\"}", ctx.detached.auxiliary.lanes[0].json);
    try t.expectEqual(try ipv4.parse("172.28.0.66"), ctx.detached.endpoints[0].?.ip);
    config.NetworkingConfig = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"EndpointsConfig":{"demo_default":{"IPAMConfig":{"IPv4Address":"172.28.0.64"}}}}
    , .{});
    try t.expectError(error.DuplicateIPAddress, ctx.assignment());
}

test "Compose network sidecar pins a same-project target without registering an endpoint" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    // Safety: init populates every active slot before network admission.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    const member = pool.records[1];
    const hash: [64]u8 = @splat('a');
    const name = "demo-web-1";
    member.state = .running;
    member.identity = @splat('b');
    member.detached.private = true;
    member.detached.name_len = name.len;
    @memcpy(member.detached.name[0..name.len], name);
    member.detached.identity = try compose.Identity.init(.{ .project = "demo", .service = "web", .hash = &hash }, name);
    var config = Config{
        .Image = "alpine",
        .HostConfig = .{ .NetworkMode = "container:" ++ name },
        .WickCompose = .{ .project = "other", .service = "probe", .hash = &hash },
    };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    defer ctx.detached.clearMetadata();
    try t.expectError(error.NetworkOwnerRequired, ctx.network());
    config.WickCompose.?.project = "demo";
    try t.expectEqual(Progress.proceed, try ctx.network());
    try t.expectEqual(Progress.proceed, try ctx.metadata("/containers/create?name=demo-probe-1"));
    try t.expectEqual(Progress.proceed, try ctx.endpoints());
    try t.expectEqualSlices(u8, &member.identity, &ctx.detached.network_peer.?.id);
    try t.expect(!ctx.private and !ctx.online and ctx.detached.pid_peer == null and ctx.service_name.len == 0);
}

test "IPC joining requires an explicit same-project grant and inherits the target size" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    // Safety: init populates each active slot before admission.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    const member = pool.records[1];
    const hash: [64]u8 = @splat('a');
    const name = "demo-db-1";
    member.state = .running;
    member.identity = @splat('f');
    member.detached.name_len = name.len;
    @memcpy(member.detached.name[0..name.len], name);
    member.detached.identity = try compose.Identity.init(.{ .project = "demo", .service = "db", .hash = &hash }, name);
    member.detached.mount_limits.shm = 8 << 20;
    var config = Config{
        .Image = "alpine",
        .HostConfig = .{ .NetworkMode = "wick", .IpcMode = "container:" ++ name },
        .WickCompose = .{ .project = "demo", .service = "probe", .hash = &hash },
    };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    defer ctx.detached.clearMetadata();
    var security = config.HostConfig;
    try t.expectError(error.IpcOwnerRequired, ctx.authorizeIpc(&security, false));
    member.detached.ipc_shareable = true;
    config.WickCompose.?.project = "other";
    try t.expectError(error.IpcOwnerRequired, ctx.authorizeIpc(&security, false));
    config.WickCompose.?.project = "demo";
    security.ShmSize = 4096;
    try t.expectError(error.ConflictingSharedMemory, ctx.authorizeIpc(&security, false));
    security.ShmSize = 0;
    try ctx.authorizeIpc(&security, false);
    try t.expectEqualSlices(u8, &member.identity, &ctx.detached.ipc_peer.?.id);
    try t.expectEqual(8 << 20, ctx.detached.mount_limits.shm);
    try t.expect(ctx.detached.namespacePeer().?.kind == .ipc);
    security = config.HostConfig;
    security.NetworkMode = "container:other";
    try t.expectError(error.UnsupportedNamespace, ctx.authorizeIpc(&security, false));
    security.NetworkMode = security.IpcMode;
    try ctx.authorizeIpc(&security, false);
    try t.expect(try ctx.standardMode(security.NetworkMode));
    try t.expect(ctx.detached.namespacePeer().?.kind == .network_ipc);
}

test "VolumesFrom pins project mounts, narrows access and excludes private grants" {
    const t = std.testing;
    var server = Server{ .listener = -1, .volumes = true };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    var access: std.atomic.Value(u8) = .init(0);
    server.project = .{ .path = "/project", .writable = true, .access = &access };
    const provider = pool.records[1];
    provider.state = .exited;
    provider.identity = @splat('a');
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    provider.detached.identity = try compose.Identity.init(.{ .project = "demo", .service = "db", .number = 2, .hash = id }, "demo-db-2");
    provider.detached.setMounts(&.{
        .{ .name = "cache", .target = "/cache", .relative = "nested/logs", .read_only = true },
        .{ .name = "project", .target = "/data", .source = .live, .relative = "data" },
        .{ .name = "project", .target = "/private", .source = .live, .relative = "secret" },
        .{ .name = "/var/run/docker.sock", .target = "/var/run/docker.sock", .source = .guest },
        .{ .name = "old", .target = "/override" },
    });
    provider.detached.protectMounts(&.{.{ .Type = "bind", .Target = "/private", .Source = "/project/secret", .WickPrivate = true }});
    var config = Config{
        .Image = "demo",
        .WickCompose = .{ .project = "demo", .service = "app", .hash = id },
        .HostConfig = .{ .NetworkMode = "none", .VolumesFrom = &.{id ++ ":ro"}, .Mounts = &.{.{ .Type = "volume", .Source = "new", .Target = "/override" }} },
    };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    try ctx.mountsPlan();
    const items = ctx.selected.slice();
    try t.expectEqual(3, items.len);
    try t.expect(items[0].read_only and items[1].read_only and !items[2].read_only);
    try t.expectEqualStrings("data", items[0].relative);
    try t.expectEqualStrings("nested/logs", items[1].relative);
    try t.expectEqualStrings("new", items[2].name);
    config.HostConfig.VolumesFrom = &.{id ++ ":rw"};
    try ctx.mountsPlan();
    try t.expect(!ctx.selected.entries[0].read_only and ctx.selected.entries[1].read_only);
    // The lower-priority service mount is displaced by the last live
    // provider. Repeating the same provider earlier cannot widen access.
    config.HostConfig.Mounts = &.{.{ .Type = "volume", .Source = "lower", .Target = "/override", .WickLaterSources = 2 }};
    config.HostConfig.VolumesFrom = &.{ id ++ ":rw", id ++ ":ro" };
    try ctx.mountsPlan();
    try t.expectEqualStrings("old", ctx.selected.entries[2].name);
    try t.expect(ctx.selected.entries[0].read_only and ctx.selected.entries[2].read_only);
    config.WickCompose.?.project = "elsewhere";
    try t.expectError(error.MissingVolumeProvider, ctx.mountsPlan());
    config.WickCompose.?.project = "demo";
    provider.identity = @splat('f');
    try t.expectError(error.MissingVolumeProvider, ctx.mountsPlan());
    config.HostConfig.VolumesFrom = &.{id ++ ":xx"};
    try t.expectError(error.UnsupportedMount, ctx.mountsPlan());
}

test "stored Docker bridge constrains automatic and static addresses and port bindings" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    // Safety: init populates both records before lookup.
    var pool: @import("Pool.zig") = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const subnet = try ipv4.Pool.init("172.28.0.0/24", null);
    @memcpy(pool.bridge.network[0..3], "lab");
    pool.bridge.length = 3;
    pool.bridge.subnet = subnet;
    pool.bridge.binding_default = .loopback;
    try pool.bridge.reservations.save(.{
        .pool = subnet,
        .dynamic = try ipv4.Range.init(subnet, "172.28.0.64/30"),
        .reserved = &.{try ipv4.parse("172.28.0.64")},
    });
    const json = "{\"router\":\"172.28.0.64\"}";
    @memcpy(pool.bridge.aux_bytes[0..json.len], json);
    pool.bridge.aux_len = json.len;
    var config = Config{ .Image = "alpine", .HostConfig = .{ .NetworkMode = "lab" } };
    var ctx = Create{ .slot = &server, .fd = -1, .value = &config, .image_run = true, .fixture = null, .connected = false };
    try t.expectEqual(Progress.proceed, try ctx.network());
    try ctx.assignAddress();
    defer ctx.detached.auxiliary.clear();
    try t.expectEqual(try ipv4.parse("172.28.0.65"), ctx.detached.endpoints[0].?.ip);
    try t.expectEqualStrings(json, ctx.detached.auxiliary.lanes[0].json);
    try ctx.storeBindingDefaults();
    try t.expectEqual(publish.Address.loopback, ctx.detached.binding_defaults[0].?);
    config.NetworkingConfig = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"EndpointsConfig":{"lab":{"IPAMConfig":{"IPv4Address":"172.28.0.64"}}}}
    , .{});
    try t.expectError(error.DuplicateIPAddress, ctx.assignment());
}
