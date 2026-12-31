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
    Tty: bool = false,
    AttachStdout: bool = false,
    AttachStderr: bool = false,
    OpenStdin: bool = false,
    AttachStdin: bool = false,
    User: []const u8 = "",
    Hostname: []const u8 = "",
    WorkingDir: []const u8 = "",
    Cmd: ?[]const []const u8 = null,
    Env: ?[]const []const u8 = null,
    Entrypoint: ?[]const []const u8 = null,
    StopSignal: ?[]const u8 = null,
    StopTimeout: ?i64 = null,
    Healthcheck: ?@import("../container/health.zig").Config = null,
    ExposedPorts: ?std.json.Value = null,
    WickSecrets: ?[]const u8 = null,
    NetworkingConfig: ?std.json.Value = null,
    WickNetworkAliases: []const []const u8 = &.{},
    WickVIP: u16 = 0,
    WickCompose: ?compose.Owner = null,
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
    try value.HostConfig.dnsConfig().validate();
    _ = try @import("../container/health.zig").Config.effective(null, value.Healthcheck);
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
        .detached = .{
            .stop_timeout_s = if (value.StopTimeout) |seconds|
                try @import("../container/stop_timeout.zig").validate(seconds)
            else
                null,
        },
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
    if (image_run) try create.detached.setHostname(value.Hostname, &self.identity);
    if (image_run) {
        if (try create.prepareImage() != .proceed) return;
        if (try create.stage(config.arena.allocator()) != .proceed) return;
    }
    try create.commit(next);
}

fn reject(fd: i32, status: []const u8, body: []const u8) !Progress {
    try Server.respond(fd, status, body);
    return .replied;
}

fn authorize(ctx: *Create) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const image_run = ctx.image_run;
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
    if (!@import("../container/policy.zig").accepts(security, value.User, image_run)) {
        const message = "{\"message\":\"unsupported container security options\"}";
        return reject(ctx.fd, "400 Bad Request", message);
    }
    const caps = try @import("../container/capabilities.zig").parse(security.CapAdd orelse &.{});
    if (caps.mask != 0 and (self.pool == null or host_pid or peer != null))
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"capabilities require a managed container with a private PID namespace\"}");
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

fn network(ctx: *Create) !Progress {
    const self = ctx.slot;
    const value = ctx.value;
    const image_run = ctx.image_run;
    const args = value.Cmd orelse &.{};
    const has_volumes = ctx.hasVolumes();
    const net = value.HostConfig.NetworkMode;
    if (try hostMode(ctx, net)) |reply| return reply;
    const standard = ctx.detached.host_network or std.mem.eql(u8, net, "none") or
        (image_run and (net.len == 0 or std.mem.eql(u8, net, "default")));
    if (value.WickCompose) |owner| {
        try owner.validateMode(net, value.WickVIP);
    }
    const managed = self.pool != null and self.pool.?.bridge.length != 0;
    const external = managed and self.pool.?.bridge.matches(net);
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
    try value.HostConfig.dnsConfig().validateNetwork(private, image_run);
    if ((!standard and !ctx.connected and !private) or has_volumes or (value.Tty and !self.primary().streams) or
        (!image_run and args.len != 0 and ctx.fixture == null))
    {
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"unsupported fixture config\"}");
    }
    const default_network = net.len == 0 or std.mem.eql(u8, net, "default");
    const publishable = if (self.pool != null) private or default_network else !std.mem.eql(u8, net, "none");
    const can_publish = self.nat != null and image_run and publishable;
    const limits = @import("../container/Limits.zig").parse(value.HostConfig) catch {
        const message = "{\"message\":\"invalid or unsupported limits\"}";
        return reject(ctx.fd, "400 Bad Request", message);
    };
    if (!image_run and limits.enabled()) return error.UnsupportedLimits;
    if (try ctx.resolvePorts(can_publish) != .proceed) return .replied;
    const online = can_publish or ctx.detached.host_network;
    try ctx.validateVIP(private);
    ctx.external = external;
    ctx.private = private;
    ctx.online = online;
    ctx.detached.limits = limits;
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
    ctx.bindings = publish.parse(host, allowed) catch
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"unsupported port mapping\"}");
    try detached.exposed.mergeMap(ctx.value.ExposedPorts);
    for (ctx.bindings.slice()) |binding| try detached.exposed.add(binding.target());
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
        if (config.config) |defaults| try detached.exposed.mergeMap(defaults.ExposedPorts);
        try ctx.bindings.publishAll(&detached.exposed, allowed);
        ctx.expected_manifest = digest;
    }
    return .proceed;
}

fn mountsPlan(ctx: *Create) !void {
    const self = ctx.slot;
    const value = ctx.value;
    const image_run = ctx.image_run;
    const connected = ctx.connected;
    var host = value.HostConfig;
    const private_tmp = image_run and try mounts.takeTmp(&host);
    const selected = if (image_run)
        try mounts.imageMounts(host, self.project, self.volumes)
    else
        mounts.List{};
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
        if (extra_hosts.len != 0 and @import("../network/extra_hosts.zig").conflicts(v.target))
            return error.ExtraHostsMountConflict;
        if (host.dnsConfig().configured() and @import("../network/dns_config.zig").conflicts(v.target))
            return error.DNSMountConflict;
        if (private_tmp and (std.mem.eql(u8, v.target, "/tmp") or std.mem.startsWith(u8, v.target, "/tmp/")))
            return error.ConflictingMounts;
        if (@import("../container/runtime_secrets.zig").conflicts(v.target)) secret_conflict = v.target;
    }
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
        if (self.pool == null or !image_run or host.AutoRemove or value.Tty)
            return reject(ctx.fd, "400 Bad Request", "{\"message\":\"restart requires a pool container without auto-remove or TTY\"}");
        for (ctx.selected.slice()) |v| {
            if (v.source.projectBind() and v.source != .live) return error.RestartNeedsLiveProject;
        }
    }
    detached.tty = value.Tty;
    detached.read_only_root = host.ReadonlyRootfs;
    detached.setMounts(ctx.selected.slice());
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
    if (ctx.external and self.pool.?.bridge.shared() and container_name.len == 0) {
        var nonce: [8]u8 = undefined;
        try self.image_store.?.io.randomSecure(&nonce);
        const name = try std.fmt.bufPrint(&detached.name, "wick-{x}", .{nonce});
        detached.name_len = name.len;
    }
    if (!image_run and extra_hosts.len != 0) return error.UnsupportedFixture;
    detached.extra_hosts = try @import("../network/extra_hosts.zig").Stored.init(extra_hosts, private);
    detached.dns = try @import("../network/dns_config.zig").Stored.init(host.dnsConfig());
    try detached.annotations.save(host.Annotations);
    detached.labels = try @import("../container/labels.zig").Stored.create(detached.identity, value.Labels, container_name);
    return .proceed;
}

const ipv4 = @import("../network/ipam.zig");
fn assignment(ctx: *Create) !?ipv4.Request {
    const native = if (ctx.value.WickCompose) |owner| owner.allocation else null;
    if (ctx.external) {
        if (native != null) return error.UnsupportedIPAM;
        const bridge = &ctx.slot.pool.?.bridge;
        const ip = try bridge.requested(ctx.value.NetworkingConfig);
        if (bridge.subnet) |range| return .{ .pool = range, .ip = ip };
        return null;
    }
    try @import("../network/ComposeNetwork.zig").validateImplicit(ctx.value.HostConfig.NetworkMode, ctx.value.NetworkingConfig);
    if (native != null and (!ctx.private or ctx.value.WickCompose.?.layout.len != 0)) return error.UnsupportedIPAM;
    return native;
}

fn assignAddress(ctx: *Create) !void {
    const req = try ctx.assignment() orelse return;
    if (ctx.value.WickVIP != 0 or req.reserved.len > 128) return error.UnsupportedIPAM;
    try req.pool.validate();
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
        const ep = slot.detached.endpoint orelse return error.NetworkOverlap;
        if (!std.meta.eql(ep.pool, req.pool)) return error.NetworkOverlap;
        if (ep.ip == req.ip) return error.DuplicateIPAddress;
        used[count] = ep.ip;
        count += 1;
    }
    const ip = if (req.ip != 0) req.ip else try req.pool.next(used[0..count]);
    try req.pool.check(ip);
    ctx.detached.endpoint = .{ .ip = ip, .pool = req.pool };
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
    const alias = if (value.WickCompose) |owner| owner.service else if (ctx.external)
        try self.pool.?.bridge.endpointAlias(detached.labels.external == .none, value.Labels, value.NetworkingConfig, canonical)
    else
        container_name;
    try ctx.configureAliases();
    const service_name = if (private) alias else "";
    if (private and !@import("../network/discovery.zig").valid(service_name))
        return reject(ctx.fd, "400 Bad Request", "{\"message\":\"wick requires a DNS label as container name\"}");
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

fn configureAliases(ctx: *Create) !void {
    const value = ctx.value;
    const detached = &ctx.detached;
    if (value.WickNetworkAliases.len != 0) {
        if (value.WickCompose == null or !ctx.private) return error.UnsupportedAlias;
        if (value.WickNetworkAliases.len > @import("../network/discovery.zig").extra_names_max)
            return error.TooManyAliases;
        for (value.WickNetworkAliases) |name| try detached.network_aliases.append(name);
    } else if (ctx.external and value.WickCompose == null) {
        detached.network_aliases = try ctx.slot.pool.?.bridge.endpointAliases(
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
    const label = if (dns.valid(fallback)) fallback else ctx.service_name;
    const aliases = ctx.detached.network_aliases.slice();
    if (aliases.len == 0) return label;
    return std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ label, aliases });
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
                self.base_index = pool.selectBase(digest) catch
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
            .retain_root = self.pool != null and !host.AutoRemove and ctx.peer == null and
                (!detached.project or self.project.?.shared()),
            .user = value.User,
            .hostname = detached.hostname[0..detached.hostname_len],
            .endpoint = detached.endpoint,
            .membership = if (value.WickCompose) |owner| owner.membership else 1,
            .container_alias = try ctx.launchAliases(a),
            .stop_signal = value.StopSignal orelse "",
            .stored_signal = &detached.stop_signal,
            .stored_user = &detached.user,
            .cap_add = detached.added.mask,
            .allow_image_init = self.pool != null and pending == null and (host.CapDrop == null or host.CapDrop.?.len == 0),
            .shared_pid = detached.host_pid or detached.pid_peer != null,
            .stored_command = &detached.command,
            .stored_environment = &detached.environment,
            .extra_hosts = host.ExtraHosts orelse &.{},
            .dns = host.dnsConfig(),
            .vip_port = value.WickVIP,
            .bindings = routes.slice(),
            .exposed = &detached.exposed,
            .expected_manifest = ctx.expected_manifest,
            .egress = ctx.online and self.pool != null,
            .probe = value.Healthcheck,
            .resolved = if (self.pool != null) &detached.probe else null,
            .env = value.Env orelse &.{},
            .tty = value.Tty,
            .entrypoint = value.Entrypoint,
            .read_only_root = detached.read_only_root,
            .private_tmp = detached.private_tmp,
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
    detached.extra_hosts = .{};
    detached.dns = .{};
    detached.labels = .{};
    detached.annotations = .{};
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
