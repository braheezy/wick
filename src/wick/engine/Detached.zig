// Docker Engine API v1.52 ContainerInspect, ContainerLogs, ContainerStop,
// ContainerKill, ContainerPause, ContainerUnpause, ContainerRestart and ContainerDelete. Owned by the session worker.
const Detached = @This();
const std = @import("std");
const Server = @import("../server.zig");
const protocol = @import("../transport/protocol.zig");

const Lifecycle = protocol.Lifecycle;
const Probe = @import("../transport/probe.zig");

const mounts_api = @import("../container/mount.zig");
// Container metadata outlives request storage. Keep only the relative
// source for binds and reconstruct the inspect path from the pinned grant.
const StoredMount = struct {
    shareable: bool = false,
    no_copy: bool = false,
    subpath: [256]u8 = @splat(0),
    subpath_len: u16 = 0,
    source: [256]u8 = undefined,
    source_len: u16,
    target: [256]u8 = undefined,
    target_len: u16,
    read_only: bool,
    bind: bool,
    image_mount: bool = false,
    live: bool,
    file: bool,
    created: bool,

    fn name(self: *const StoredMount) []const u8 {
        return self.source[0..self.source_len];
    }
};

const health = @import("../container/health.zig");
policy: @import("../container/restart.zig") = .{},
restarting: bool = false,
manual_handoff: bool = false,
restart_count: u32 = 0,
startup_exits: u32 = 0,
last_startup_exit: u8 = 0,
probe: health.Stored = .{},
health_state: health.State = .{},
health_fd: i32 = -1,
health_details: bool = false,
last_failure: ?Probe = null,
paused: bool = false,
control_fd: i32 = -1,
control: u8 = 0,
pending_control: bool = false,
stop_timeout: ?u8 = null,
publish_all: bool = false,
explicit_binding_count: usize = 0,
stop_signal: Lifecycle.StoredSignal = .{},
stop_override: ?u8 = null,
restart_override: ?u8 = null,
enabled: bool = false,
attach: @import("Attach.zig") = .{},
tty: bool = false,
open_stdin: bool = false,
// Creation configuration is independent of the current attachment connection.
configured_streams: struct {
    stdin: bool = false,
    stdout: bool = false,
    stderr: bool = false,
} = .{},
attach_stdin: bool = false,
attach_stdout: bool = false,
attach_stderr: bool = false,
identity: @import("../compose/wire.zig").Identity = .{},
command: @import("../container/Command.zig") = .{},
environment: @import("../container/Environment.zig") = .{},
labels: @import("../container/labels.zig").Stored = .{},
annotations: @import("../container/Annotations.zig") = .{},
user: @import("../container/identity.zig").Stored = .{},
extra_hosts: @import("../network/extra_hosts.zig").Stored = .{},
limits: @import("../container/Limits.zig") = .{},
cpuset: [@import("../container/Limits.zig").cpuset_max]u8 = @splat(0),
cpuset_len: u8 = 0,
interface_names: [8][16]u8 = @splat(@splat(0)),
gateway_priorities: [8]i64 = @splat(0),
link_local: ?@import("../network/LinkLocal.zig") = null,
macs: @import("../network/interfaces.zig").Macs = @splat(@splat(0)),
sysctls: @import("../container/Sysctls.zig") = .{},
process_limits: @import("../container/ProcessLimits.zig") = .{},
container_init: ?bool = null,
group_add: @import("../container/identity.zig").GroupNames = .{},
blkio_weight_discarded: bool = false,
mounts: [mounts_api.limit]StoredMount = undefined,
mount_count: usize = 0,
read_only: bool = true,
read_only_root: bool = false,
private_tmp: bool = false,
mount_limits: @import("../container/MountLimits.zig") = .{},
host_pid: bool = false,
host_network: bool = false,
control_socket: bool = false,
guest_pid: u32 = 0,
explicit_private_pid: bool = false,
pid_peer: ?PidPeer = null,
network_peer: ?PidPeer = null,
ipc_peer: ?PidPeer = null,
ipc_shareable: bool = false,
explicit_private_ipc: bool = false,
project: bool = false,
created_s: i64 = 0,
created_ns: i96 = 0,
started_ns: u64 = 0,
private: bool = false,
added: @import("../container/capabilities.zig") = .{},
dropped: @import("../container/capabilities.zig").Drops = .{},
first_member: bool = false,
alias: [63]u8 = undefined,
alias_len: usize = 0,
network_aliases: @import("../network/discovery.zig").Aliases = .{},
endpoints: @import("../network/ipam.zig").Endpoints = @splat(null),
binding_defaults: @import("../network/publish.zig").Defaults = @splat(null),
network_labels: @import("../network/NetworkLabels.zig") = .{},
auxiliary: @import("../network/Auxiliary.zig") = .{},
reservations: [8]@import("../network/ipam.zig").Reservations = @splat(.{}),
hostname: [64]u8 = @splat(0),
hostname_len: usize = 0,
domainname: [64]u8 = @splat(0),
domain_len: usize = 0,
links: @import("../network/extra_hosts.zig").Stored = .{},
exposed: @import("../network/Exposed.zig") = .{},
dns_servers: @import("../network/resolv.zig").Stored = .{},
dns_search: @import("../network/resolv.zig").Stored = .{},
dns_options: @import("../network/resolv.zig").Stored = .{},
name: [64]u8 = undefined,
name_len: usize = 0,
image: [256]u8 = undefined,
image_len: usize = 0,
stats: @import("Stats.zig") = .{},
stop_fd: i32 = -1,
remove_on_exit: bool = false,
waiters: [8]struct { fd: i32 = -1, removal: bool = false } = @splat(.{}),
grace: ?u8 = null,
logs: @import("Logs.zig") = .{},
// Console-only transports enforce a cumulative wire budget.
used: usize = 0,

// Linux v6.12.121 include/linux/threads.h, PID_MAX_LIMIT on arm64.
// This is display metadata only. Never use it to signal a host process.
pub fn pidFrame(self: *Detached, data: []const u8) !void {
    // Policy and manual handoffs clear the previous PID at process exit.
    if (self.guest_pid != 0) return error.BadGuestFrame;
    if (data.len == 0 or data.len > 7 or data[0] == '0')
        return error.BadGuestFrame;
    for (data) |ch| if (!std.ascii.isDigit(ch)) return error.BadGuestFrame;
    const pid = std.fmt.parseInt(u32, data, 10) catch return error.BadGuestFrame;
    if (pid <= 1 or pid >= 4 * 1024 * 1024) return error.BadGuestFrame;
    self.guest_pid = pid;
}

pub const PidPeer = struct {
    index: u16,
    id: [64]u8,
    kind: protocol.NamespaceJoin = .pid,
};

pub fn setMounts(self: *Detached, entries: []const mounts_api.Named) void {
    self.read_only = true;
    self.project = false;
    self.mount_count = entries.len;
    for (self.mounts[0..entries.len], entries) |*entry, item| {
        entry.shareable = item.source == .volume or item.source == .live or item.source.localBind();
        entry.subpath_len = 0;
        entry.no_copy = item.no_copy;
        if (item.source == .volume or item.source == .image) {
            entry.subpath_len = @intCast(item.relative.len);
            @memcpy(entry.subpath[0..item.relative.len], item.relative);
        }
        entry.image_mount = item.source == .image;
        entry.bind = item.source != .volume;
        entry.created = false;
        entry.live = item.source == .live;
        entry.file = item.file;
        if (item.source.projectBind()) {
            self.project = true;
            self.read_only = self.read_only and item.read_only;
        }
        const src = if (item.source.projectBind()) item.relative else item.name;
        entry.source_len = @intCast(src.len);
        entry.target_len = @intCast(item.target.len);
        @memcpy(entry.source[0..src.len], src);
        @memcpy(entry.target[0..item.target.len], item.target);
        entry.read_only = item.read_only;
    }
}

pub fn protectMounts(self: *Detached, specs: []const mounts_api.Mount) void {
    for (specs) |spec| {
        if (!spec.WickPrivate) continue;
        for (self.mounts[0..self.mount_count]) |*entry| {
            if (std.mem.eql(u8, spec.Target, entry.target[0..entry.target_len])) entry.shareable = false;
        }
    }
}

// Engine v1.52 HostConfig.VolumesFrom. Borrow mount details only during
// synchronous create. setMounts copies them before the pool can advance.
pub fn inheritMounts(self: *const Detached, selected: *mounts_api.List, order: *mounts_api.Inheritance, ro: bool, project: ?mounts_api.Project, volumes: bool) !void {
    for (self.mounts[0..self.mount_count]) |*entry| {
        if (!entry.shareable) continue;
        const target = entry.target[0..entry.target_len];
        if (!order.claim(selected, target)) continue;
        const read_only = ro or entry.read_only;
        if (entry.bind) {
            const export_root = project orelse return error.NoExport;
            if (!export_root.shared()) return error.NoExport;
            if (!read_only and !export_root.writable) return error.ReadOnlyProject;
        } else if (!volumes) return error.NoVolumeDisk;
        try selected.insert(.{
            .source = if (!entry.bind) .volume else if (entry.live) .live else .local,
            .name = if (entry.live) "project" else entry.name(),
            .relative = if (entry.live) entry.name() else entry.subpath[0..entry.subpath_len],
            .file = entry.file,
            .target = target,
            .read_only = read_only,
            .no_copy = true,
        });
    }
}

// Only successful guest mount acknowledgements can mark a volume new.
pub fn volumeCreated(self: *Detached, name: []const u8) void {
    for (self.mounts[0..self.mount_count]) |*entry| {
        if (!entry.bind and std.mem.eql(u8, entry.name(), name)) entry.created = true;
    }
}

const Volume = @import("../compose/wire.zig").Volume;

pub fn namedVolumes(self: *const Detached, storage: *[mounts_api.limit]Volume) []const Volume {
    var count: usize = 0;
    for (self.mounts[0..self.mount_count]) |*entry| {
        if (entry.bind) continue;
        storage[count] = .{ .name = entry.name(), .created = entry.created };
        count += 1;
    }
    return storage[0..count];
}

pub fn usesVolume(self: *const Detached, name: []const u8) bool {
    for (self.mounts[0..self.mount_count]) |*entry| {
        if (!entry.bind and std.mem.eql(u8, entry.name(), name)) return true;
    }
    return false;
}

pub fn init(path: []const u8, image: []const u8) !Detached {
    var self: Detached = .{};
    try self.setNameAndImage(path, image);
    return self;
}

// Moby v28.5.1 daemon/container.go newContainer uses the short container
// ID when Config.Hostname is empty. Keep it stable across renames.
pub fn setHostname(self: *Detached, requested: []const u8, id: *const [64]u8) !void {
    const name = if (requested.len > 0) requested else id[0..12];
    try @import("../network/extra_hosts.zig").validateHostname(name);
    @memcpy(self.hostname[0..name.len], name);
    self.hostname_len = name.len;
}

pub fn setNameAndImage(self: *Detached, path: []const u8, image: []const u8) !void {
    std.debug.assert(self.name_len == 0 and self.image_len == 0);
    if (image.len > self.image.len) return error.InvalidImage;
    @memcpy(self.image[0..image.len], image);
    self.image_len = image.len;
    if (std.mem.indexOfScalar(u8, path, '?')) |at| {
        const query = path[at + 1 ..];
        if (query.len == 0) return;
        if (!std.mem.startsWith(u8, query, "name=")) return error.UnsupportedQuery;
        const name = query[5..];
        if (name.len == 0 or name.len > self.name.len or !std.ascii.isAlphanumeric(name[0]))
            return error.InvalidName;
        for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.')
                return error.InvalidName;
        }
        @memcpy(self.name[0..name.len], name);
        self.name_len = name.len;
    }
}

// Docker Engine API v1.52 ContainerAttach, non-TTY multiplexed streams.
// A running TTY with open stdin retains an input channel between attachments.
pub fn streamMode(self: *const Detached, attached: bool) @import("../transport/stream_wire.zig").Mode {
    if (self.tty) return if (self.open_stdin) .interactive else .tty;
    if (!attached) return .detached(self.open_stdin);
    if (self.attach_stdin) return .duplex;
    return if (self.open_stdin) .output_open else .output;
}

pub fn selectStreams(self: *Detached, path: []const u8) !void {
    const at = std.mem.indexOfScalar(u8, path, '?') orelse return error.MissingStream;
    var fields = std.mem.splitScalar(u8, path[at + 1 ..], '&');
    var stream = false;
    var input = false;
    var out = false;
    var err = false;
    var keys_seen = false;
    while (fields.next()) |field| {
        if (!stream and std.mem.eql(u8, field, "stream=1")) {
            stream = true;
        } else if (!input and std.mem.eql(u8, field, "stdin=1")) {
            input = true;
        } else if (!out and std.mem.eql(u8, field, "stdout=1")) {
            out = true;
        } else if (!err and std.mem.eql(u8, field, "stderr=1")) {
            err = true;
        } else if (!keys_seen and std.mem.startsWith(u8, field, "detachKeys=")) {
            const keys = @import("../runtime/detach_keys.zig");
            var scratch: [keys.count_max]u8 = undefined;
            // Docker CLI v29.10.2 filters its TTY input before sending it.
            _ = try keys.parseQuery(field["detachKeys=".len..], &scratch);
            keys_seen = true;
        } else return error.UnsupportedQuery;
    }
    if (!stream or (!input and !out and !err)) return error.MissingStream;
    // A subscription cannot open guest stdin after container creation.
    self.attach_stdin = input and self.open_stdin;
    self.attach_stdout = out;
    self.attach_stderr = err;
}

pub fn forward(self: *Detached, server: *Server, kind: u8, bytes: []const u8) void {
    std.debug.assert(kind == 'O' or kind == 'E');
    std.debug.assert(bytes.len > 0 and bytes.len <= protocol.log_chunk);
    const selected = if (kind == 'O') self.attach_stdout else self.attach_stderr;
    if (!selected) return;
    var packet: [8 + protocol.log_chunk]u8 = @splat(0);
    packet[0] = if (kind == 'O') 1 else 2;
    std.mem.writeInt(u32, packet[4..8], @intCast(bytes.len), .big);
    @memcpy(packet[8..][0..bytes.len], bytes);
    Server.send(server.attached, packet[0 .. 8 + bytes.len]) catch {
        Server.close(server.attached);
        server.attached = -1;
        self.attach_stdout = false;
        self.attach_stderr = false;
    };
}

pub fn exitStatus(self: *const Detached, data: []const u8, pooled: bool) !u8 {
    const overflow = std.mem.endsWith(u8, data, "!");
    if (overflow and (!pooled or self.used != protocol.log_limit)) return error.BadGuestFrame;
    const digits = data[0 .. data.len - @intFromBool(overflow)];
    if (digits.len == 0 or digits.len > 3) return error.BadGuestFrame;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.BadGuestFrame;
    const code = std.fmt.parseInt(u8, digits, 10) catch return error.BadGuestFrame;
    if (code == 0 and self.attach.truncated) return 125;
    if (overflow and (self.attach_stdout or self.attach_stderr)) return 125;
    return code;
}

pub fn append(self: *Detached, kind: u8, hex: []const u8, buf: *[protocol.log_chunk]u8) ![]const u8 {
    if (kind != 'O' and kind != 'E') return error.BadGuestFrame;
    if (hex.len == 0 or hex.len > protocol.log_chunk * 2 or hex.len % 2 != 0)
        return error.BadGuestFrame;
    if (self.used + hex.len / 2 > protocol.log_limit) return error.OutputLimit;
    const bytes = try std.fmt.hexToBytes(buf, hex);
    self.used += bytes.len;
    self.logs.append(kind, bytes);
    return bytes;
}

pub fn matches(self: *const Detached, path: []const u8) ?[]const u8 {
    const prefix = "/containers/";
    if (self.name_len == 0 or !std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    if (!std.mem.eql(u8, std.mem.sliceTo(rest, '/'), self.name[0..self.name_len])) return null;
    return rest[self.name_len..];
}

pub fn clearMetadata(self: *Detached) void {
    self.labels.clear();
    self.annotations.clear();
    self.auxiliary.clear();
    self.network_labels.clear();
    self.links.clear();
    self.dns_servers.clear();
    self.dns_search.clear();
    self.dns_options.clear();
    self.extra_hosts.clear();
    self.command.clear();
    self.environment.clear();
}

pub fn entryExtra(self: *const Detached) usize {
    // A control byte in Command may expand to a six-byte JSON escape.
    const endpoint: usize = if (self.private) 560 * @as(usize, @popCount(self.identity.membership)) else 0;
    return 80 * self.exposed.len + self.annotations.json.len + self.labels.json.len + 6 * self.command.text.len + endpoint;
}

// Engine v1.52 ContainerList. Emit a single snapshot of all occupied slots.
fn listState(self: *const Detached, server: *const Server) []const u8 {
    return if (self.restarting) "restarting" else if (self.paused) "paused" else @tagName(server.state);
}

fn newestFirst(_: void, a: *Server, b: *Server) bool {
    return a.detached.created_ns > b.detached.created_ns;
}

pub fn list(self: *const Detached, server: *Server, fd: i32, path: []const u8) !void {
    const size = @import("../container/inspect_size.zig").requested(path) catch
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"invalid size query\"}");
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    var query = @import("../container/labels.zig").Query.parseFor(arena.allocator(), path, .containers) catch
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"invalid container list filter\"}");
    const single = [_]*Server{server};
    const slots: []const *Server = if (server.pool) |pool| pool.all() else &single;
    query.extra.resolve(slots) catch
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"unknown or ambiguous filter container\"}");
    const count = slots.len;
    const List = @import("InspectSize.zig").List;
    // An extra ContainerList port object fits in 80 bytes. VIP replicas
    // still carry at most one entry each in the original 1 KiB budget.
    var extra: usize = @import("../network/publish.zig").per_pool * 80 + self.entryExtra();
    if (server.pool) |pool| {
        for (pool.extra) |*peer| extra += peer.detached.entryExtra();
    }
    const size_extra = if (size) count * List.entry_extra else 0;
    const bytes = try std.heap.page_allocator.alloc(
        u8,
        count * (1024 + (64 + mounts_api.name_max) * mounts_api.limit) + extra + size_extra,
    );
    var transferred = false;
    defer if (!transferred) std.heap.page_allocator.free(bytes);
    var result = std.Io.Writer.fixed(bytes);
    try result.writeByte('[');
    // Sort a bounded snapshot so slot reuse cannot change creation order.
    const selected = try arena.allocator().alloc(*Server, slots.len);
    var matched: usize = 0;
    for (slots) |slot| {
        if (slot.warming or slot.state == .empty) continue;
        const d = &slot.detached;
        if (!query.includes(d.listState(slot), slot.state == .running)) continue;
        if (!query.extra.matches(slot)) continue;
        if (!try query.matches(d.labels, d.identity)) continue;
        selected[matched] = slot;
        matched += 1;
    }
    if (query.limit) |limit| {
        std.mem.sort(*Server, selected[0..matched], {}, newestFirst);
        matched = @min(matched, limit);
    }
    const snapshot = if (size and matched != 0) try List.create(bytes) else null;
    defer if (snapshot) |pending| {
        if (!transferred) pending.destroy(false);
    };
    for (selected[0..matched]) |slot| {
        if (result.buffered().len > 1) try result.writeByte(',');
        try slot.detached.writeEntry(slot, &result);
        if (snapshot) |pending| try pending.append(slot, &result);
    }
    try result.writeByte(']');
    if (snapshot) |pending| {
        transferred = try pending.start(fd, result.end);
        return;
    }
    try Server.respond(fd, "200 OK", result.buffered());
}

pub fn writeEntry(self: *const Detached, server: *const Server, writer: *std.Io.Writer) !void {
    const id: []const u8 = &server.identity;
    var full: [65]u8 = undefined;
    const name = if (self.name_len == 0) id else self.name[0..self.name_len];
    var status: [32]u8 = undefined;
    var volumes: [mounts_api.limit]struct { Type: []const u8, Name: []const u8 } = undefined;
    for (self.mounts[0..self.mount_count], 0..) |*item, i| {
        volumes[i] = .{
            .Type = if (item.image_mount) "image" else if (item.bind) "bind" else "volume",
            .Name = if (item.bind) "" else item.name(),
        };
    }
    var network_buffer: [network_max]u8 = undefined;
    const publish = @import("../network/publish.zig");
    var ports: [publish.per_service + @import("../network/Exposed.zig").limit]publish.ListPort = undefined;
    for (server.bindings.slice(), 0..) |binding, i| {
        ports[i] = .{ .Type = @tagName(binding.protocol), .IP = binding.address.text(), .PublicPort = binding.host, .PrivatePort = binding.guest };
    }
    var port_count = server.bindings.len;
    for (self.exposed.slice()) |entry| {
        if (entry.published(server.bindings.slice())) continue;
        ports[port_count] = .{ .IP = "", .Type = @tagName(entry.protocol), .PrivatePort = entry.number };
        port_count += 1;
    }
    try std.json.Stringify.value(.{
        .Mounts = volumes[0..self.mount_count],
        .Id = id,
        .Names = .{try std.fmt.bufPrint(&full, "/{s}", .{name})},
        .Image = self.image[0..self.image_len],
        .NetworkSettings = .{ .Networks = self.networks(server, &network_buffer) },
        .Command = self.command.text,
        .Created = self.created_s,
        .Labels = self.labels.view(self.identity),
        .HostConfig = .{ .Annotations = self.annotations },
        .Ports = ports[0..if (server.state == .running) port_count else 0],
        .State = self.listState(server),
        .Status = switch (server.state) {
            .running => self.runningStatus(),
            .exited => try std.fmt.bufPrint(&status, "Exited ({d})", .{server.exit_code}),
            .created => "Created",
            .empty => unreachable,
        },
    }, .{}, writer);
}

fn runningStatus(self: *const Detached) []const u8 {
    if (self.restarting) return "Restarting";
    if (self.paused) return "Up (Paused)";
    if (self.probe.len == 0) return "Up";
    return switch (self.health_state.Status) {
        .starting => "Up (health: starting)",
        .healthy => "Up (healthy)",
        .unhealthy => "Up (unhealthy)",
    };
}

const network_max = @import("../compose/wire.zig").network_max;

pub fn networks(self: *const Detached, server: *const Server, buffer: *[network_max]u8) Networks {
    if (!self.private) return .{};
    const bridge = &server.pool.?.bridge;
    const active = server.state == .running;
    const ip = if (active) @import("../network/discovery.zig").addresses[server.index] else null;
    const aliases: EndpointAliases = .{
        .container = self.name[0..self.name_len],
        .primary = self.alias[0..self.alias_len],
        .extra = self.network_aliases,
    };
    if (bridge.length != 0) return .{
        .interface_names = self.interface_names,
        .reservations = &self.reservations,
        .gateway_priorities = self.gateway_priorities,
        .link_local = self.link_local,
        .macs = self.macs,
        .name = bridge.name(),
        .id = &bridge.id,
        .ip = ip,
        .endpoints = self.endpoints,
        .aliases = aliases,
    };
    const name = if (self.identity.networkOwner()) |owner| owner.networkName(buffer) else "wick";
    return .{
        .interface_names = self.interface_names,
        .reservations = &self.reservations,
        .gateway_priorities = self.gateway_priorities,
        .link_local = self.link_local,
        .macs = self.macs,
        .name = name,
        .ip = ip,
        .endpoints = self.endpoints,
        .layout = self.identity.layout[0..self.identity.layout_len],
        .membership = self.identity.membership,
        .aliases = aliases,
    };
}

const EndpointAliases = struct {
    lane: u3 = 0,
    container: []const u8 = "",
    primary: []const u8 = "",
    extra: @import("../network/discovery.zig").Aliases = .{},

    pub fn jsonStringify(self: EndpointAliases, writer: *std.json.Stringify) !void {
        const dns = @import("../network/discovery.zig");
        try writer.beginArray();
        if (dns.validName(self.container)) try writer.write(self.container);
        if (dns.validName(self.primary) and !std.ascii.eqlIgnoreCase(self.container, self.primary))
            try writer.write(self.primary);
        if (self.extra.len != 0) {
            var names = std.mem.splitScalar(u8, self.extra.slice(), 0);
            while (names.next()) |raw| {
                const alias = dns.parseAlias(raw) orelse continue;
                if (alias.bits & (@as(u8, 1) << self.lane) == 0) continue;
                const name = alias.name;
                if (std.ascii.eqlIgnoreCase(name, self.container)) continue;
                if (std.ascii.eqlIgnoreCase(name, self.primary)) continue;
                try writer.write(name);
            }
        }
        try writer.endArray();
    }
};

const Networks = struct {
    binding_defaults: @import("../network/publish.zig").Defaults = @splat(null),
    network_labels: ?*const @import("../network/NetworkLabels.zig") = null,
    auxiliary: ?*const @import("../network/Auxiliary.zig") = null,
    interface_names: [8][16]u8 = @splat(@splat(0)),
    reservations: ?*const [8]@import("../network/ipam.zig").Reservations = null,
    gateway_priorities: [8]i64 = @splat(0),
    link_local: ?@import("../network/LinkLocal.zig") = null,
    macs: @import("../network/interfaces.zig").Macs = @splat(@splat(0)),
    aliases: EndpointAliases = .{},
    endpoints: @import("../network/ipam.zig").Endpoints = @splat(null),
    layout: []const u8 = "",
    membership: u8 = 1,

    name: []const u8 = "",
    id: []const u8 = "",
    ip: ?[4]u8 = null,

    pub fn contains(self: Networks, key: []const u8) bool {
        if (std.mem.eql(u8, self.name, key)) return true;
        var names = std.mem.splitScalar(u8, self.layout, ',');
        var bits = self.membership;
        while (names.next()) |name| : (bits >>= 1) {
            if (bits & 1 != 0 and std.mem.eql(u8, name, key)) return true;
        }
        return false;
    }

    pub fn jsonStringify(self: Networks, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        if (self.layout.len == 0) {
            if (self.name.len != 0) try self.writeEndpoint(writer, self.name, 0);
        } else {
            var names = std.mem.splitScalar(u8, self.layout, ',');
            var bits = self.membership;
            var lane: u8 = 0;
            while (names.next()) |name| : (lane += 1) {
                if (bits & 1 != 0) try self.writeEndpoint(writer, name, lane);
                bits >>= 1;
            }
        }
        try writer.endObject();
    }
    fn writeEndpoint(self: Networks, writer: *std.json.Stringify, name: []const u8, lane: u8) !void {
        var bytes: [15]u8 = undefined;
        const address = if (self.ip) |ip|
            std.fmt.bufPrint(&bytes, "{d}.{d}.{d}.{d}", .{
                ip[0], @import("../network/discovery.zig").subnet(lane), ip[2], ip[3],
            }) catch unreachable
        else
            "";
        try writer.objectField(name);
        var aliases = self.aliases;
        aliases.lane = @intCast(lane);
        const mac = self.macs[lane];
        const buffer = @import("../network/interfaces.zig").formatMac(mac);
        const text: []const u8 = if (std.mem.eql(u8, &mac, &@import("../network/interfaces.zig").empty)) "" else &buffer;
        // Moby v1.57.0 types/network/endpoint.go. IPAddress is the live
        // lease. IPAMConfig.IPv4Address holds only an explicit request.
        const Options = struct { @"com.docker.network.endpoint.ifname": []const u8 };
        const interface = std.mem.sliceTo(&self.interface_names[lane], 0);
        const opts: ?Options = if (interface.len == 0) null else .{ .@"com.docker.network.endpoint.ifname" = interface };
        const metadata = if (self.network_labels) |labels| labels.view(lane) else null;
        const local = if (self.link_local) |ll| (if (ll.lane == lane) ll else null) else null;
        var config: @import("../network/LinkLocal.zig").Inspect = .{ .local = local };
        if (self.endpoints[lane]) |ep| {
            const ipam = @import("../network/ipam.zig");
            var gw: [15]u8 = undefined;
            var cidr: [18]u8 = undefined;
            var dynamic: ?[]const u8 = null;
            if (self.reservations) |limits| {
                if (limits[lane].requested) config.requested = ep.ip;
                if (limits[lane].dynamic) |r| dynamic = try r.cidrText(&cidr);
            }
            try writer.write(.{
                .DriverOpts = opts,
                .WickBindingDefault = if (self.binding_defaults[lane]) |bind_ip| bind_ip.text() else null,
                .WickNetworkLabels = metadata,
                .WickIPRange = dynamic,
                .WickAuxAddresses = if (self.auxiliary) |aux| aux.lanes[lane] else null,
                .GwPriority = self.gateway_priorities[lane],
                .IPAMConfig = if (config.requested != null or local != null) config else null,
                .MacAddress = text,
                .IPAddress = if (self.ip != null) ipam.text(&bytes, ep.ip) else @as([]const u8, ""),
                .IPPrefixLen = ep.pool.prefix,
                .Gateway = ipam.text(&gw, ep.pool.gateway),
                .Aliases = aliases,
                .NetworkID = if (self.id.len != 0) self.id else @as([]const u8, &ipam.networkId(name, ep.pool)),
            });
        } else {
            const ipam = @import("../network/ipam.zig");
            const generated = ipam.networkId(name, ipam.lanePool(@intCast(lane)));
            const id: []const u8 = if (self.id.len != 0) self.id else &generated;
            try writer.write(.{
                .DriverOpts = opts,
                .WickBindingDefault = if (self.binding_defaults[lane]) |bind_ip| bind_ip.text() else null,
                .WickNetworkLabels = metadata,
                .GwPriority = self.gateway_priorities[lane],
                .IPAMConfig = if (local != null) config else null,
                .MacAddress = text,
                .IPAddress = address,
                .NetworkID = id,
                .Aliases = aliases,
            });
        }
    }
};

pub fn namespacePeer(self: *const Detached) ?PidPeer {
    var peer = self.pid_peer orelse self.network_peer orelse self.ipc_peer orelse return null;
    peer.kind = protocol.NamespaceJoin.encode(.{
        .pid = self.pid_peer != null,
        .network = self.network_peer != null,
        .ipc = self.ipc_peer != null,
    });
    return peer;
}

fn inspectDrops(self: *const Detached) @import("../container/capabilities.zig").Drops {
    if (!self.dropped.empty()) return self.dropped;
    return .{ .all = !std.mem.eql(u8, self.user.get(), "0:0") };
}

fn inspectIpcMode(self: *const Detached, buffer: []u8) ![]const u8 {
    if (self.ipc_peer) |peer| return std.fmt.bufPrint(buffer, "container:{s}", .{peer.id});
    if (self.ipc_shareable) return "shareable";
    return if (self.explicit_private_ipc) "private" else "";
}

fn inspectPidMode(self: *const Detached, buffer: []u8) ![]const u8 {
    if (self.pid_peer) |peer| return std.fmt.bufPrint(buffer, "container:{s}", .{peer.id});
    if (self.host_pid) return "host";
    return if (self.explicit_private_pid) "private" else "";
}

fn inspectNetworkMode(self: *const Detached, online: bool, name: []const u8) []const u8 {
    if (self.host_network) return "host";
    if (self.private) return name;
    return if (online) "default" else "none";
}

// The settings limit bounds argv, env and cwd together. Inspect emits
// argv twice and the pre-encoded environment and directory once.
const InspectBuffer = [
    24576 + @import("../network/NetworkLabels.zig").bytes_max + @import("../network/Auxiliary.zig").bytes_max + 8 * 240 + mounts_api.limit * 2048 + 40 * @import("../network/Exposed.zig").limit + @import("../compose/dependency_label.zig").max_bytes + @import("../container/labels.zig").bytes_max + @import("../compose/wire.zig").ProjectSource.bytes_max + 5120 + 64 +
        @import("../container/Annotations.zig").bytes_max +
        2 * @import("../container/launch.zig").settings_max
]u8;

// Engine API v1.52 ContainerInspect.HostConfig.Mounts carries the
// requested options that the top-level MountPoint view omits.
const StorageMounts = struct {
    entries: []const StoredMount,

    pub fn jsonStringify(self: StorageMounts, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        for (self.entries) |*entry| {
            if (entry.bind and !entry.image_mount) continue;
            const subpath = entry.subpath[0..entry.subpath_len];
            const target = entry.target[0..entry.target_len];
            if (entry.image_mount) {
                try writer.write(.{
                    .Type = "image",
                    .Source = entry.name(),
                    .Target = target,
                    .ReadOnly = true,
                    .ImageOptions = .{ .Subpath = subpath },
                });
            } else {
                try writer.write(.{
                    .Type = "volume",
                    .Source = entry.name(),
                    .Target = target,
                    .ReadOnly = entry.read_only,
                    .VolumeOptions = .{ .Subpath = subpath, .NoCopy = entry.no_copy },
                });
            }
        }
        try writer.endArray();
    }
};

fn configuredBindings(
    self: *const Detached,
    server: *const Server,
) []const @import("../network/publish.zig").Binding {
    const bindings = server.requested_bindings.slice();
    if (!self.publish_all) return bindings;
    std.debug.assert(self.explicit_binding_count <= bindings.len);
    return bindings[0..self.explicit_binding_count];
}

const InspectMount = struct {
    Type: []const u8 = "volume",
    Driver: []const u8 = "local",
    Name: []const u8,
    Source: []const u8,
    Destination: []const u8,
    RW: bool,
};

fn inspectMounts(
    self: *const Detached,
    server: *const Server,
    paths: *[mounts_api.limit][1281]u8,
    mounts: *[mounts_api.limit]InspectMount,
) ![]const InspectMount {
    for (self.mounts[0..self.mount_count], 0..) |*item, i| {
        const src = if (item.image_mount or !item.bind or std.mem.startsWith(u8, item.name(), "/")) item.name() else if (item.source_len == 0)
            server.project.?.path
        else
            try std.fmt.bufPrint(&paths[i], "{s}/{s}", .{ server.project.?.path, item.name() });
        mounts[i] = .{
            .Type = if (item.image_mount) "image" else if (item.bind) "bind" else "volume",
            .Driver = if (item.bind) "" else "local",
            .Source = src,
            .Name = if (item.bind) "" else item.name(),
            .Destination = item.target[0..item.target_len],
            .RW = !item.read_only,
        };
    }
    return mounts[0..self.mount_count];
}

fn inspectEndpoints(self: *const Detached, server: *const Server, buffer: *[network_max]u8) Networks {
    var result = self.networks(server, buffer);
    result.auxiliary = &self.auxiliary;
    result.binding_defaults = self.binding_defaults;
    result.network_labels = &self.network_labels;
    return result;
}

pub fn inspect(
    self: *const Detached,
    server: *const Server,
    fd: i32,
    id: []const u8,
    sizes: ?@import("../container/inspect_size.zig").Sizes,
) !void {
    var mount_buffer: [48]u8 = undefined;
    var network_peer_buffer: ["container:".len + 64]u8 = undefined;
    var ipc_buffer: ["container:".len + 64]u8 = undefined;
    var pid_buffer: ["container:".len + 64]u8 = undefined;
    var timestamp: [31]u8 = undefined;
    var health_args: [33][]const u8 = undefined;
    var network_buffer: [network_max]u8 = undefined;
    const endpoints = self.inspectEndpoints(server, &network_buffer);
    const Command = @import("../container/Command.zig");
    var args_buffer: [Command.count_max][]const u8 = undefined;
    const argv = self.command.argv(&args_buffer);
    const parts = self.command.parts(argv);
    // Safety: only the prefix initialized by the fixed writer is sent.
    var buffer: InspectBuffer = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const name = if (self.name_len == 0) id else self.name[0..self.name_len];
    var full: [65]u8 = undefined;
    var paths: [mounts_api.limit][1281]u8 = undefined;
    var mounts: [mounts_api.limit]InspectMount = undefined;
    try std.json.Stringify.value(.{
        .Mounts = try self.inspectMounts(server, &paths, &mounts),
        .Id = id,
        .Name = try std.fmt.bufPrint(&full, "/{s}", .{name}),
        .Path = if (argv.len != 0) argv[0] else "",
        .Args = if (argv.len != 0) argv[1..] else argv,
        .Config = .{
            .ExposedPorts = self.exposed,
            .Entrypoint = parts.entrypoint,
            .Cmd = parts.cmd,
            .Env = self.environment,
            .WorkingDir = parts.working_dir,
            .Domainname = self.domainname[0..self.domain_len],
            .Hostname = self.hostname[0..self.hostname_len],
            .Healthcheck = self.probe.load(&health_args),
            .Tty = self.tty,
            .OpenStdin = self.open_stdin,
            .AttachStdin = self.configured_streams.stdin,
            .AttachStdout = self.configured_streams.stdout,
            .AttachStderr = self.configured_streams.stderr,
            .Labels = self.labels.view(self.identity),
            .Image = self.image[0..self.image_len],
            .User = self.user.get(),
            .StopSignal = self.stop_signal.get(),
            .StopTimeout = self.stop_timeout,
        },
        .RestartCount = self.restart_count,
        .HostConfig = .{
            .Mounts = StorageMounts{ .entries = self.mounts[0..self.mount_count] },
            .Annotations = self.annotations,
            .LogConfig = self.logs.config,
            .RestartPolicy = self.policy.wire(),
            .AutoRemove = server.automatic,
            .PublishAllPorts = self.publish_all,
            .PortBindings = @import("../network/publish.zig").Ports{ .bindings = self.configuredBindings(server) },
            .Links = self.links,
            .Dns = self.dns_servers,
            .DnsSearch = self.dns_search,
            .DnsOptions = self.dns_options,
            .ExtraHosts = self.extra_hosts,
            .NetworkMode = if (self.network_peer) |peer|
                try std.fmt.bufPrint(&network_peer_buffer, "container:{s}", .{peer.id})
            else
                self.inspectNetworkMode(server.online, endpoints.name),
            .IpcMode = try self.inspectIpcMode(&ipc_buffer),
            .PidMode = try self.inspectPidMode(&pid_buffer),
            .Privileged = false,
            .ReadonlyRootfs = self.read_only_root,
            .ShmSize = self.mount_limits.shm,
            .StorageOpt = if (self.mount_limits.upper) |bytes| .{ .size = try std.fmt.bufPrint(&mount_buffer, "{d}", .{bytes}) } else null,
            .Tmpfs = if (self.private_tmp) @import("../container/MountLimits.zig").Wire{ .limits = &self.mount_limits } else null,
            .CapAdd = self.added,
            .CapDrop = self.inspectDrops(),
            .SecurityOpt = &[_][]const u8{"no-new-privileges"},
            .PidsLimit = self.limits.pids,
            .Ulimits = self.process_limits.slice(),
            .Sysctls = self.sysctls,
            .GroupAdd = self.group_add,
            .Umask = self.process_limits.mask,
            .Init = self.container_init,
            .BlkioWeight = @as(u16, 0),
            .CgroupnsMode = if (self.limits.cgroup_mode == .default) "" else @tagName(self.limits.cgroup_mode),
            .CgroupParent = if (self.limits.parent) |*parent| parent.get() else "",
            .MemorySwap = self.limits.memory_swap,
            .CpusetCpus = self.cpuset[0..self.cpuset_len],
            .OomScoreAdj = self.limits.oom_score,
            .MemoryReservation = self.limits.reservation_bytes,
            .CpuShares = self.limits.cpu_shares,
            .Memory = self.limits.memory_bytes,
            .NanoCpus = self.limits.nano_cpus,
            .CpuPeriod = self.limits.cpu_period_us,
            .CpuQuota = self.limits.cpu_quota_us,
        },
        .NetworkSettings = .{ .Networks = endpoints, .Ports = @import("../network/publish.zig").Ports{
            .bindings = if (server.state == .running) server.bindings.slice() else &.{},
            .exposed = if (server.state == .running) self.exposed.slice() else &.{},
        } },
        .State = .{
            .Pid = self.guest_pid,
            .Status = self.listState(server),
            .Health = if (self.probe.len != 0) self.health_state else null,
            .StartedAt = if (self.started_ns == 0) "0001-01-01T00:00:00Z" else @import("Logs.zig").stamp(self.started_ns, &timestamp)[0..30],
            .Restarting = self.restarting,
            .Paused = self.paused,
            .Running = server.state == .running,
            .ExitCode = server.exit_code,
        },
    }, .{}, &writer);
    if (sizes) |size| {
        std.debug.assert(writer.buffered()[writer.end - 1] == '}');
        writer.end -= 1;
        try writer.print(",\"SizeRw\":{d},\"SizeRootFs\":{d}}}", .{ size.writable, size.root });
    }
    try Server.respond(fd, "200 OK", writer.buffered());
}

fn handleInspect(
    self: *const Detached,
    server: *Server,
    fd: i32,
    id: []const u8,
    path: []const u8,
) !void {
    const size = @import("../container/inspect_size.zig").requested(path) catch
        return Server.respond(fd, "400 Bad Request", "{\"message\":\"invalid size query\"}");
    if (size) return @import("InspectSize.zig").start(server, fd);
    return self.inspect(server, fd, id, null);
}

// Wick pool v1 P carries the last exit code while waiting, then + after
// successful setup. The slot, waiters, logs and port reservations survive.
pub fn policyFrame(self: *Detached, server: *Server, data: []const u8) !void {
    if (self.policy.mode == .no or self.manual_handoff) return error.BadGuestFrame;
    if (std.mem.eql(u8, data, "+")) {
        if (!self.restarting) return error.BadGuestFrame;
        self.restarting = false;
        self.started_ns = @import("c").clock_gettime_nsec_np(@import("c").CLOCK_REALTIME);
        server.exit_code = 0;
    } else {
        if (self.restarting or data.len == 0 or data.len > 3) return error.BadGuestFrame;
        for (data) |ch| if (!std.ascii.isDigit(ch)) return error.BadGuestFrame;
        const code = std.fmt.parseInt(u8, data, 10) catch return error.BadGuestFrame;
        if (self.policy.mode == .@"on-failure" and code == 0) return error.BadGuestFrame;
        self.guest_pid = 0;
        self.restarting = true;
        self.restart_count +|= 1;
        server.exit_code = code;
        self.health_state = .{};
        self.last_failure = null;
        if (self.probe.len != 0) {
            self.startup_exits +|= 1;
            self.last_startup_exit = code;
            if (try self.restartFailure()) |sample| self.endHealth(sample);
        }
        self.paused = false;
    }
}

pub fn blocksExec(self: *const Detached) bool {
    return self.restarting or self.paused or self.stop_fd >= 0 or self.control == Lifecycle.pause or self.control >= Lifecycle.restart;
}

pub fn completeControl(self: *Detached, success: bool) void {
    if (self.control_fd < 0) return;
    if (self.manual_handoff and success) {
        self.restarting = false;
        self.manual_handoff = false;
    }
    if (success) {
        if (self.control >= Lifecycle.restart) {
            self.resetHealth();
            self.started_ns = @import("c").clock_gettime_nsec_np(@import("c").CLOCK_REALTIME);
        }
        if (self.control == Lifecycle.pause) self.paused = true;
        if (self.control == Lifecycle.unpause) self.paused = false;
    }
    Server.respond(self.control_fd, if (success) "204 No Content" else "409 Conflict", if (success) "" else "{\"message\":\"container control failed\"}") catch |err| {
        std.log.debug("control client closed: {s}", .{@errorName(err)});
    };
    Server.close(self.control_fd);
    self.control_fd = -1;
    self.control = 0;
    self.pending_control = false;
}

// Engine API v1.52 ContainerStop and ContainerRestart query parameters.
const StopOptions = struct {
    seconds: u8 = 10,
    signal: ?u8 = null,

    fn parse(path: []const u8) !StopOptions {
        return parseDefault(path, 10);
    }

    fn parseDefault(path: []const u8, fallback_s: u8) !StopOptions {
        var result = StopOptions{ .seconds = fallback_s };
        const at = std.mem.findScalar(u8, path, '?') orelse return result;
        var parts = std.mem.splitScalar(u8, path[at + 1 ..], '&');
        var timeout = false;
        while (parts.next()) |part| {
            if (std.mem.cutPrefix(u8, part, "signal=")) |value| {
                if (result.signal != null) return error.UnsupportedSignal;
                result.signal = try Lifecycle.parseSignal(value);
                continue;
            }
            const raw = std.mem.cutPrefix(u8, part, "t=") orelse return error.UnsupportedTimeout;
            if (timeout) return error.UnsupportedTimeout;
            timeout = true;
            for (raw) |byte| if (!std.ascii.isDigit(byte)) return error.UnsupportedTimeout;
            result.seconds = std.fmt.parseInt(u8, raw, 10) catch return error.UnsupportedTimeout;
            if (result.seconds > protocol.grace_max_s) return error.UnsupportedTimeout;
        }
        return result;
    }
};

pub fn graceSeconds(path: []const u8) !u8 {
    return (try StopOptions.parse(path)).seconds;
}

fn stopOptions(self: *const Detached, path: []const u8) !StopOptions {
    return StopOptions.parseDefault(path, self.stop_timeout orelse 10);
}

fn queueStop(self: *Detached, fd: i32, path: []const u8, kill: bool) !void {
    const options = if (kill) StopOptions{ .seconds = 0 } else try self.stopOptions(path);
    self.stop_override = options.signal;
    self.grace = options.seconds;
    self.stop_fd = fd;
}

pub fn handle(
    self: *Detached,
    server: *Server,
    fd: i32,
    request: Server.Request,
    id: []const u8,
    action: []const u8,
) !bool {
    const get = std.mem.eql(u8, request.method, "GET");
    const post = std.mem.eql(u8, request.method, "POST");
    const kill = std.mem.eql(u8, action, "/kill");
    if (get and std.mem.eql(u8, action, "/json")) {
        try self.handleInspect(server, fd, id, request.path);
    } else if (get and std.mem.eql(u8, action, "/logs")) {
        try self.logs.request(server, fd, request.path);
    } else if (get and std.mem.eql(u8, action, "/stats")) {
        try self.stats.request(server, fd, request.path);
    } else if (post and std.mem.eql(u8, action, "/resize")) {
        if (!self.tty or server.state != .running) return error.NotTerminal;
        self.attach.size = try terminalSize(request.path);
        try Server.respond(fd, "200 OK", "");
    } else if (post and (kill or std.mem.eql(u8, action, "/pause") or std.mem.eql(u8, action, "/unpause") or
        std.mem.eql(u8, action, "/restart") or std.mem.eql(u8, action, "/stop")))
    {
        // Engine v1.52 ContainerStop returns 304 for an already stopped
        // container. Compose down stops all members including exited jobs.
        if (std.mem.eql(u8, action, "/stop") and
            (server.state == .exited or server.state == .created))
        {
            _ = try graceSeconds(request.path);
            try Server.respond(fd, "304 Not Modified", "");
            return true;
        }
        try self.queueControl(server, fd, request.path, action, kill);
    } else return false;
    return true;
}

fn queueControl(self: *Detached, server: *Server, fd: i32, path: []const u8, action: []const u8, kill: bool) !void {
    const conflict = "{\"message\":\"container lifecycle conflict\"}";
    if (server.state != .running or self.stop_fd >= 0 or self.control_fd >= 0) {
        try Server.respond(fd, "409 Conflict", conflict);
        return;
    }
    const query = path[std.mem.indexOfScalar(u8, path, '?') orelse path.len ..];
    const sig = if (kill) try Lifecycle.signal(query) else 0;
    if (sig == 9 or std.mem.eql(u8, action, "/stop")) {
        try self.queueStop(fd, path, kill);
        return;
    }
    const restart = std.mem.eql(u8, action, "/restart");
    const thaw = std.mem.eql(u8, action, "/unpause");
    // A live export retains its grant across in-place pool restart.
    // Replica and writeback sessions require a fresh sync boundary.
    const needs_sync = self.project and (server.pool == null or
        server.project.?.replica or server.project.?.writeback);
    if (self.restarting or self.paused != thaw or (restart and ((server.pool == null and server.online) or
        server.execution.state == .running or
        self.stats.fd >= 0 or server.refresh != .idle or needs_sync)))
    {
        try Server.respond(fd, "409 Conflict", conflict);
        return;
    }
    if (!kill and !restart and query.len != 0) return error.UnsupportedQuery;
    const options = if (restart) try self.stopOptions(path) else StopOptions{};
    self.restart_override = options.signal;
    self.control = if (kill) sig else if (restart) Lifecycle.restart + options.seconds else if (thaw) Lifecycle.unpause else Lifecycle.pause;
    self.pending_control = true;
    self.control_fd = fd;
}

pub fn canRemoveRunning(self: *const Detached, force: bool) bool {
    return self.stop_fd < 0 and self.control_fd < 0 and force;
}

pub fn removeRunning(self: *Detached, fd: i32, force: bool) !void {
    if (self.canRemoveRunning(force)) {
        self.grace = 0;
        self.stop_fd = fd;
        self.remove_on_exit = true;
    } else try Server.respond(fd, "409 Conflict", "{\"message\":\"container is running\"}");
}

pub fn completeStop(self: *Detached) void {
    if (self.stop_fd < 0) return;
    // A disconnected client cannot undo the delivered signal.
    Server.respond(self.stop_fd, "204 No Content", "") catch |err| {
        std.log.debug("stop client closed: {s}", .{@errorName(err)});
    };
    Server.close(self.stop_fd);
    self.stop_fd = -1;
    self.grace = null;
}

test "default hostname follows the short ID and explicit hostnames stay bounded" {
    var state: Detached = .{};
    const id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try state.setHostname("", id);
    try std.testing.expectEqualStrings("0123456789ab", state.hostname[0..state.hostname_len]);
    try state.setHostname("web.example", id);
    try std.testing.expectEqualStrings("web.example", state.hostname[0..state.hostname_len]);
    try std.testing.expectError(error.InvalidHostName, state.setHostname("a\nb", id));
}

test "detached names match a complete path component" {
    const service = try init("/containers/create?name=srv-1", "alpine");
    try std.testing.expectEqualStrings("/logs", service.matches("/containers/srv-1/logs").?);
    try std.testing.expect(service.matches("/containers/srv-10/logs") == null);
    try std.testing.expectError(error.InvalidName, init("?name=../bad", "img"));
    try std.testing.expectError(error.InvalidName, init("?name=" ++ @as([65]u8, @splat(97)), "img"));
    try std.testing.expectError(error.InvalidImage, init("", &@as([257]u8, @splat(97))));
}

test "detached streams preserve binary bytes and reject malformed or excess output" {
    var service: Detached = .{};
    defer service.logs.clear();
    var buf: [protocol.log_chunk]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0, 10 }, try service.append('O', "000a", &buf));
    try std.testing.expectEqualSlices(u8, &.{255}, try service.append('E', "ff", &buf));
    try std.testing.expectError(error.BadGuestFrame, service.append('O', "a", &buf));
    try std.testing.expectError(error.BadGuestFrame, service.append('X', "00", &buf));
    const excess: [2 * (protocol.log_chunk + 1)]u8 = @splat('a');
    try std.testing.expectError(error.BadGuestFrame, service.append('E', &excess, &buf));
    try std.testing.expectEqual(3, service.used);
    service.used = protocol.log_limit - 1;
    _ = try service.append('E', "aa", &buf);
    try std.testing.expectError(error.OutputLimit, service.append('O', "ff", &buf));
}

test "stop requests have bounded decimal deadlines and kill uses Linux signal numbers" {
    try std.testing.expectEqual(10, try graceSeconds("/stop"));
    try std.testing.expectEqual(30, try graceSeconds("/stop?t=30"));
    try std.testing.expectEqual(9, try Lifecycle.signal("?signal=KILL"));
    try std.testing.expectEqual(15, try Lifecycle.signal("?signal=sigterm"));
    try std.testing.expectEqual(10, try Lifecycle.signal("?signal=USR1"));
    try std.testing.expectEqual(12, try Lifecycle.signal("?signal=12"));
    for ([_][]const u8{ "0", "32", "255", "SIG", "1_2", "HUP&t=1" }) |bad| {
        var query: [64]u8 = undefined;
        try std.testing.expectError(error.UnsupportedSignal, Lifecycle.signal(try std.fmt.bufPrint(&query, "?signal={s}", .{bad})));
    }
    for ([_][]const u8{ "31", "256", "-1", "1_0", "", "2&t=1" }) |seconds| {
        var buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/stop?t={s}", .{seconds});
        try std.testing.expectError(error.UnsupportedTimeout, graceSeconds(path));
    }
}

test "pooled attach rejects unsupported streams and distinguishes log truncation" {
    const t = std.testing;
    var service: Detached = .{};
    try t.expectError(error.MissingStream, service.selectStreams("/attach?stdout=1"));
    try service.selectStreams("/attach?stream=1&stdin=1");
    try t.expect(!service.attach_stdin);
    try t.expect(!service.attach_stdout and !service.attach_stderr);
    service.open_stdin = true;
    try service.selectStreams("/attach?stream=1&stdin=1");
    try t.expect(service.attach_stdin);
    try t.expectEqual(.duplex, service.streamMode(true));
    try t.expectError(error.MissingStream, service.selectStreams("/attach?stream=1"));
    try t.expectError(error.UnsupportedQuery, service.selectStreams(
        "/attach?stream=1&stdin=1&stdin=1",
    ));
    service.open_stdin = false;
    try service.selectStreams("/attach?stream=1&stdin=1");
    try t.expectError(error.UnsupportedQuery, service.selectStreams("/attach?stream=1&stdout=1&stdout=1"));
    try t.expect(!service.attach_stdout and !service.attach_stderr);
    try t.expectError(error.BadGuestFrame, service.exitStatus("0!", true));
    service.used = protocol.log_limit;
    try t.expectEqual(7, try service.exitStatus("7!", true));
    try t.expectError(error.BadGuestFrame, service.exitStatus("0!", false));
    try t.expectError(error.InvalidDetachKeys, service.selectStreams(
        "/attach?stderr=1&stream=1&detachKeys=ctrl-invalid",
    ));
    try service.selectStreams("/attach?stderr=1&stream=1&detachKeys=ctrl-a%2Cb");
    try t.expect(!service.attach_stdout and service.attach_stderr);
    try t.expectEqual(7, try service.exitStatus("7", true));
    try t.expectEqual(125, try service.exitStatus("0!", true));
    try t.expectError(error.BadGuestFrame, service.exitStatus("256", true));
}

test "attachment subscriptions preserve the configured streams" {
    const t = std.testing;
    var service: Detached = .{
        .configured_streams = .{ .stdin = true, .stdout = true },
    };
    try service.selectStreams("/attach?stream=1&stderr=1");
    try t.expect(service.configured_streams.stdin);
    try t.expect(service.configured_streams.stdout);
    try t.expect(!service.configured_streams.stderr);
    try t.expect(!service.open_stdin);
    try t.expect(!service.attach_stdin);
    try t.expect(!service.attach_stdout);
    try t.expect(service.attach_stderr);
}

// Engine API v1.52 ContainerResize. Pack two Linux winsize fields.
pub fn terminalSize(path: []const u8) !u32 {
    const at = std.mem.indexOfScalar(u8, path, '?') orelse return error.BadSize;
    var fields = std.mem.splitScalar(u8, path[at + 1 ..], '&');
    var width: u16 = 0;
    var height: u16 = 0;
    while (fields.next()) |field| {
        if (field.len < 3 or field[1] != '=') return error.BadSize;
        for (field[2..]) |ch| if (!std.ascii.isDigit(ch)) return error.BadSize;
        const n = try std.fmt.parseInt(u16, field[2..], 10);
        if (n == 0) return error.BadSize;
        if (field[0] == 'h' and height == 0) height = n else if (field[0] == 'w' and width == 0) width = n else return error.BadSize;
    }
    if (height == 0 or width == 0) return error.BadSize;
    return (@as(u32, height) << 16) | width;
}

test "terminal dimensions require two distinct nonzero u16 fields" {
    const t = std.testing;
    try t.expectEqual(37 << 16 | 117, try terminalSize("/resize?w=117&h=37"));
    try t.expectEqual(25 << 16 | 82, try terminalSize("/resize?h=25&w=82"));
    try t.expectError(error.Overflow, terminalSize("/resize?w=65536&h=1"));
    for ([_][]const u8{ "/resize", "/resize?h=0&w=2", "/resize?w=1&w=2", "/resize?h=1", "/resize?h=-1&w=2" }) |path|
        try t.expectError(error.BadSize, terminalSize(path));
}

fn restartFailure(self: *const Detached) !?Probe {
    if (self.startup_exits == 0) return null;
    const timing = try health.Timing.init(self.probe.config);
    if (self.startup_exits < timing.retries) return null;
    return .{ .reason = .restarting, .failures = self.startup_exits, .retries = timing.retries, .exit_code = self.last_startup_exit };
}

pub fn resetHealth(self: *Detached) void {
    self.startup_exits = 0;
    self.health_state = .{};
    self.last_failure = null;
}

fn sendProbe(fd: i32, sample: Probe) !void {
    var bytes: [256]u8 = @splat(0);
    var writer = std.Io.Writer.fixed(&bytes);
    try writer.writeAll(Probe.header);
    try std.json.Stringify.value(sample, .{}, &writer);
    try writer.writeAll("\r\n\r\n");
    try Server.send(fd, writer.buffered());
}

pub fn rejectHealth(fd: i32, details: bool, sample: Probe) !void {
    if (details) try sendProbe(fd, sample);
    try Server.respond(fd, "409 Conflict", "{}");
}

// One readiness subscriber per slot. Only its worker writes to the
// nonblocking socket. A stalled subscriber cannot delay the guest ACK.
pub fn waitHealthy(self: *Detached, fd: i32, details: bool) !void {
    switch (self.health_state.Status) {
        .healthy => return Server.respond(fd, "204 No Content", ""),
        .unhealthy => return rejectHealth(fd, details, self.last_failure.?),
        .starting => {},
    }
    if (try self.restartFailure()) |sample| return rejectHealth(fd, details, sample);
    if (self.health_fd >= 0) {
        if (!@import("HealthEvents.zig").disconnected(self.health_fd))
            return rejectHealth(fd, details, .{ .reason = .busy });
        self.closeHealth();
    }
    if (details) {
        if (self.last_failure) |sample| try sendProbe(fd, sample);
    }
    self.health_fd = fd;
    self.health_details = details;
}

fn closeHealth(self: *Detached) void {
    Server.close(self.health_fd);
    self.health_fd = -1;
    self.health_details = false;
}

pub fn endHealth(self: *Detached, failure: ?Probe) void {
    if (self.health_fd < 0) return;
    defer self.closeHealth();
    const result = if (failure) |sample|
        rejectHealth(self.health_fd, self.health_details, sample)
    else
        Server.respond(self.health_fd, "204 No Content", "");
    result catch |err| std.log.debug("health client closed: {s}", .{@errorName(err)});
}

fn decimal(comptime T: type, bytes: []const u8) !T {
    if (bytes.len == 0) return error.BadGuestFrame;
    for (bytes) |byte| if (!std.ascii.isDigit(byte)) return error.BadGuestFrame;
    return std.fmt.parseInt(T, bytes, 10) catch error.BadGuestFrame;
}

pub fn healthFrame(self: *Detached, data: []const u8) !void {
    if (self.probe.len == 0 or data.len < 3 or data[1] != ' ') return error.BadGuestFrame;
    const status: health.Status = switch (data[0]) {
        '0' => .starting,
        '1' => .healthy,
        '2' => .unhealthy,
        else => return error.BadGuestFrame,
    };
    var parts = std.mem.splitScalar(u8, data[2..], ' ');
    const streak = try decimal(u32, parts.first());
    const timing = try health.Timing.init(self.probe.config);
    if ((status == .unhealthy) != (streak >= timing.retries)) return error.BadGuestFrame;
    var sample = Probe{ .failures = streak, .retries = timing.retries };
    // Legacy guests send only status and streak.
    if (parts.next()) |result| {
        if (std.mem.eql(u8, result, "T")) {
            if (streak == 0) return error.BadGuestFrame;
            sample.timeout_ms = @intCast(timing.timeout_ms);
        } else {
            const code = try decimal(u8, result);
            if ((code == 0) != (streak == 0)) return error.BadGuestFrame;
            sample.exit_code = code;
        }
        if (parts.next() != null) return error.BadGuestFrame;
    }
    self.health_state = .{ .Status = status, .FailingStreak = streak };
    self.last_failure = if (streak > 0) sample else null;
    switch (status) {
        .healthy => {
            self.startup_exits = 0;
            self.endHealth(null);
        },
        .unhealthy => self.endHealth(sample),
        .starting => if (self.health_details and streak > 0) {
            sendProbe(self.health_fd, sample) catch self.closeHealth();
        },
    }
}

test "guest health frames require a configured check and a consistent streak" {
    const t = std.testing;
    var service = Detached{};
    try t.expectError(error.BadGuestFrame, service.healthFrame("1 0"));
    service.probe.save(.{ .Test = &.{ "CMD", "true" }, .Retries = 2 });
    try service.healthFrame("1 0");
    try t.expectEqualStrings("Up (healthy)", service.runningStatus());
    for ([_][]const u8{ "3 0", "2 1", "1 2", "1 +1", "1 4294967296", "2" }) |bad| {
        try t.expectError(error.BadGuestFrame, service.healthFrame(bad));
        try t.expectEqual(health.Status.healthy, service.health_state.Status);
    }
    try service.healthFrame("2 2");
    try t.expectEqualStrings("Up (unhealthy)", service.runningStatus());
    try t.expect(service.last_failure.?.exit_code == null);
    service.resetHealth();
    try service.healthFrame("0 1 124");
    try t.expectEqual(124, service.last_failure.?.exit_code.?);
    try t.expect(service.last_failure.?.timeout_ms == null);
    for ([_][]const u8{ "2 2 0", "1 0 T", "2 2 256", "2 2 +1", "2 2 T extra", "2 2 " }) |bad| {
        try t.expectError(error.BadGuestFrame, service.healthFrame(bad));
        try t.expectEqual(124, service.last_failure.?.exit_code.?);
    }
    try service.healthFrame("2 2 T");
    try t.expectEqual(30000, service.last_failure.?.timeout_ms.?);
    try t.expect(service.last_failure.?.exit_code == null);
    try service.healthFrame("1 0 0");
    try t.expect(service.last_failure == null);
}

test "restart notifications require ordered transitions and an enabled policy" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    const d = &server.detached;
    try t.expectError(error.BadGuestFrame, d.policyFrame(&server, "1"));
    d.policy = try @import("../container/restart.zig").parse("on-failure:2");
    for ([_][]const u8{ "+", "0", "-3", "256", "1!", "" }) |bad|
        try t.expectError(error.BadGuestFrame, d.policyFrame(&server, bad));
    d.health_state.Status = .healthy;
    for ([_][]const u8{ "", "0", "1", "01", "+2", "2_", "4194304", "12345678" }) |bad|
        try t.expectError(error.BadGuestFrame, d.pidFrame(bad));
    try d.pidFrame("23");
    try t.expectError(error.BadGuestFrame, d.pidFrame("24"));
    try d.policyFrame(&server, "17");
    try t.expectEqual(0, d.guest_pid);
    try t.expect(d.blocksExec());
    try t.expectEqual(17, server.exit_code);
    try t.expectEqual(1, d.restart_count);
    try t.expect(d.health_state.Status == .starting);
    try t.expectError(error.BadGuestFrame, d.policyFrame(&server, "17"));
    try d.policyFrame(&server, "+");
    try t.expect(!d.blocksExec());
    try t.expectEqual(0, server.exit_code);
    try t.expectError(error.BadGuestFrame, d.policyFrame(&server, "+"));
}

test "stop and restart accept signal and timeout in either order" {
    const t = std.testing;
    try t.expectEqual(0, (try StopOptions.parseDefault("/stop", 0)).seconds);
    try t.expectEqual(5, (try StopOptions.parseDefault("/restart?signal=10", 5)).seconds);
    try t.expectEqual(2, (try StopOptions.parseDefault("/stop?t=2", 5)).seconds);
    const expected = StopOptions{ .seconds = 2, .signal = 10 };
    try t.expectEqual(expected, try StopOptions.parse("/stop?signal=SIGUSR1&t=2"));
    try t.expectEqual(expected, try StopOptions.parse("/restart?t=2&signal=10"));
    try t.expectError(error.UnsupportedSignal, StopOptions.parse("/stop?signal=bad"));
    try t.expectError(error.UnsupportedSignal, StopOptions.parse("/stop?signal=2&signal=3"));
}

test "automatic restarts count toward readiness until recovery or manual reset" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    const d = &server.detached;
    d.policy = try @import("../container/restart.zig").parse("always");
    d.probe.save(.{ .Test = &.{ "CMD", "true" }, .Retries = 2 });
    try d.policyFrame(&server, "1");
    try t.expect(try d.restartFailure() == null);
    try d.policyFrame(&server, "+");
    try d.policyFrame(&server, "17");
    const failure = (try d.restartFailure()).?;
    try t.expectEqual(17, failure.exit_code.?);
    try t.expectEqual(2, failure.failures);
    try d.policyFrame(&server, "+");
    try d.healthFrame("1 0 0");
    try t.expect(try d.restartFailure() == null);
    try d.policyFrame(&server, "1");
    try t.expectEqual(1, d.startup_exits);
    d.resetHealth();
    try t.expectEqual(0, d.startup_exits);
    try t.expectEqual(3, d.restart_count);
}

test "endpoint inspection includes the primary name and explicit aliases once" {
    const t = std.testing;
    var aliases: EndpointAliases = .{ .container = "target", .primary = "target" };
    try aliases.extra.append("alpha");
    try aliases.extra.append("beta");
    try aliases.extra.append("TARGET");
    const json = try std.json.Stringify.valueAlloc(t.allocator, aliases, .{});
    defer t.allocator.free(json);
    try t.expectEqualStrings("[\"target\",\"alpha\",\"beta\"]", json);
}

test "endpoint inspection retains signed gateway priorities per bridge" {
    const t = std.testing;
    var view = Networks{ .layout = "back,front", .membership = 3 };
    var limits: [8]@import("../network/ipam.zig").Reservations = @splat(.{});
    limits[1].requested = true;
    limits[1].dynamic = .{ .base = 0xac1c0040, .prefix = 26 };
    view.reservations = &limits;
    @memcpy(view.interface_names[1][0..5], "data0");
    view.link_local = .{ .lane = 1 };
    view.link_local.?.ips[0] = 0xa9fe0506;
    view.gateway_priorities[0] = -1;
    view.gateway_priorities[1] = 4;
    view.endpoints[1] = .{ .ip = 0xac1c0007, .pool = try @import("../network/ipam.zig").Pool.init("172.28.0.0/24", null) };
    const data = try std.json.Stringify.valueAlloc(t.allocator, view, .{});
    defer t.allocator.free(data);
    const Endpoint = struct {
        GwPriority: i64,
        IPAddress: []const u8,
        DriverOpts: ?struct { @"com.docker.network.endpoint.ifname": []const u8 },
        IPAMConfig: ?struct { IPv4Address: []const u8, LinkLocalIPs: []const []const u8 },
        WickIPRange: ?[]const u8 = null,
    };
    const parsed = try std.json.parseFromSlice(struct { back: Endpoint, front: Endpoint }, t.allocator, data, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try t.expectEqual(-1, parsed.value.back.GwPriority);
    try t.expectEqual(4, parsed.value.front.GwPriority);
    const front = parsed.value.front;
    try t.expectEqualStrings("", front.IPAddress);
    try t.expectEqualStrings("172.28.0.7", front.IPAMConfig.?.IPv4Address);
    try t.expectEqualStrings("169.254.5.6", front.IPAMConfig.?.LinkLocalIPs[0]);
    try t.expectEqualStrings("172.28.0.64/26", front.WickIPRange.?);
    try t.expectEqualStrings("data0", front.DriverOpts.?.@"com.docker.network.endpoint.ifname");
    try t.expect(parsed.value.back.IPAMConfig == null);
}

test "endpoint inspection hides aliases outside the selected bridge" {
    const t = std.testing;
    var aliases = EndpointAliases{ .container = "box" };
    try aliases.extra.appendScoped("02:api", 3);
    try aliases.extra.appendScoped("01:web", 3);
    for ([_][]const u8{ "[\"box\",\"web\"]", "[\"box\",\"api\"]" }, 0..) |expected, lane| {
        aliases.lane = @intCast(lane);
        const json = try std.json.Stringify.valueAlloc(t.allocator, aliases, .{});
        defer t.allocator.free(json);
        try t.expectEqualStrings(expected, json);
    }
}

test "inspect keeps volume and image options separate from binds" {
    const t = std.testing;
    var state: Detached = .{};
    state.setMounts(&.{
        .{ .name = "assets:local", .target = "/assets", .source = .image, .relative = "static", .read_only = true },
        .{ .name = "db", .target = "/data", .relative = "rows", .no_copy = true },
        .{ .name = "/tmp/local", .target = "/local", .source = .local },
    });
    const view = StorageMounts{ .entries = state.mounts[0..state.mount_count] };
    const data = try std.json.Stringify.valueAlloc(t.allocator, view, .{});
    defer t.allocator.free(data);
    try t.expect(std.mem.indexOf(u8, data, "\"ImageOptions\":{\"Subpath\":\"static\"}") != null);
    try t.expect(std.mem.indexOf(u8, data, "\"VolumeOptions\":{\"Subpath\":\"rows\",\"NoCopy\":true}") != null);
    try t.expect(std.mem.indexOf(u8, data, "/local") == null);
}

// Stop and restart overrides share the stored default without mutating it.
test "stored timeout supplies omitted stop and restart deadlines" {
    const t = std.testing;
    var detached: Detached = .{ .stop_timeout = 2 };
    try detached.queueStop(42, "/stop", false);
    try t.expectEqual(@as(?u8, 2), detached.grace);
    try detached.queueStop(42, "/stop?t=0", false);
    try t.expectEqual(@as(?u8, 0), detached.grace);
    try detached.queueStop(42, "/stop?signal=SIGUSR1", false);
    try t.expectEqual(@as(?u8, 2), detached.grace);
    try t.expectEqual(@as(?u8, 10), detached.stop_override);
    try detached.queueStop(42, "/kill", true);
    try t.expectEqual(@as(?u8, 0), detached.grace);
    try t.expectEqual(@as(?u8, 2), detached.stop_timeout);
    try t.expectEqual(2, (try StopOptions.parseDefault("/restart", 2)).seconds);
    try t.expectEqual(0, (try StopOptions.parseDefault("/restart?t=0", 2)).seconds);
    try t.expectError(error.UnsupportedTimeout, StopOptions.parseDefault("/restart?t=31", 2));
}
