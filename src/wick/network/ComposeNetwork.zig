// Docker Engine API v1.52 NetworkCreate, NetworkInspect, NetworkList,
// NetworkDelete and ContainerCreate.NetworkingConfig. Docker Compose 5.8.1
// creates a project bridge before its services, then removes it after down.
// The lifecycle worker owns this reservation across empty and stopped slots.
const std = @import("std");
const Server = @import("../server.zig");
const Pool = @import("../engine/Pool.zig");
const labels = @import("../container/labels.zig");
const wire = @import("../compose/wire.zig");
const discovery = @import("discovery.zig");
const Bridge = @This();
const ipv4 = @import("ipam.zig");
const publish = @import("publish.zig");
const Auxiliary = @import("Auxiliary.zig");
const Str = []const u8;
const eql = std.mem.eql;
const prefix = "com.docker.compose.";

internal: bool = false,
attachable: bool = false,
lane: u3 = 0,
reservations: ipv4.Reservations = .{},
// Native views borrow endpoint metadata. A stored bridge must survive
// both the request arena and value copies during restore.
auxiliary: Auxiliary.View = .{},
aux_bytes: [4096]u8 = @splat(0),
aux_len: usize = 0,
subnet: ?ipv4.Pool = null,
created_ns: i96 = 0,
id: [64]u8 = undefined,
network: [wire.network_max]u8 = undefined,
length: usize = 0,
project: [63]u8 = undefined,
project_len: usize = 0,
binding_default: ?@import("publish.zig").Address = null,
metadata: [labels.bytes_max]u8 = undefined,
metadata_len: usize = 0,

pub fn name(self: *const Bridge) Str {
    return self.network[0..self.length];
}

pub fn shared(self: *const Bridge) bool {
    return self.length != 0 and self.project_len == 0;
}

pub fn matches(self: *const Bridge, key: Str) bool {
    if (self.length == 0) return false;
    return eql(u8, self.name(), key) or (key.len >= 12 and std.mem.startsWith(u8, &self.id, key));
}

const Create = struct {
    Name: Str,
    Driver: Str = "",
    Scope: Str = "",
    IPAM: ?struct {
        Driver: Str = "default",
        Options: ?std.json.Value = null,
        Config: ?[]const std.json.Value = null,
    } = null,
    Internal: bool = false,
    Attachable: bool = false,
    Ingress: bool = false,
    ConfigOnly: bool = false,
    ConfigFrom: ?std.json.Value = null,
    Options: ?std.json.Value = null,
    EnableIPv6: ?bool = null,
    EnableIPv4: ?bool = null,
    Labels: std.json.Value = .null,
};

fn label(map: std.json.ObjectMap, key: Str) !Str {
    const value = map.get(key) orelse return error.MissingNetworkLabel;
    if (value != .string or value.string.len == 0) return error.InvalidNetworkLabel;
    return value.string;
}

fn emptyOptions(value: ?std.json.Value) bool {
    const options = value orelse return true;
    return options == .object and options.object.count() == 0;
}

pub fn auxiliaryView(self: *const Bridge) Auxiliary.View {
    if (self.aux_len == 0) return self.auxiliary;
    return .{ .json = self.aux_bytes[0..self.aux_len] };
}

fn configurePool(self: *Bridge, row: std.json.Value) !void {
    const pool = try ipv4.config(row, false);
    const aux = row.object.get("AuxiliaryAddresses");
    const limits = try ipv4.parseConstraints(pool, row.object.get("IPRange"), aux);
    self.subnet = pool;
    try self.reservations.save(.{ .pool = pool, .dynamic = limits.dynamic, .reserved = limits.addresses[0..limits.count] });
    if (aux) |value| {
        var out = std.Io.Writer.fixed(&self.aux_bytes);
        try std.json.Stringify.value(value, .{}, &out);
        self.aux_len = out.buffered().len;
    }
}

fn configure(request: Create, nonce: [32]u8) !Bridge {
    if ((request.Driver.len != 0 and !eql(u8, request.Driver, "bridge")) or
        (request.Scope.len != 0 and !eql(u8, request.Scope, "local")) or
        request.Internal or request.Ingress or
        request.ConfigOnly or request.ConfigFrom != null or
        (request.EnableIPv6 orelse false) or !(request.EnableIPv4 orelse true))
        return error.UnsupportedNetwork;
    var result = Bridge{ .attachable = request.Attachable, .binding_default = try publish.bindingDefault(request.Options), .id = std.fmt.bytesToHex(nonce, .lower) };
    if (request.IPAM) |ipam| {
        if ((ipam.Driver.len != 0 and !eql(u8, ipam.Driver, "default")) or !emptyOptions(ipam.Options)) return error.UnsupportedNetwork;
        if (ipam.Config) |config| {
            if (config.len > 1) return error.UnsupportedIPAM;
            if (config.len == 1) try result.configurePool(config[0]);
        }
    }
    try wire.validateNetwork(request.Name);
    for ([_]Str{ "none", "host", "default", "bridge", "wick", "wick-local", "create" }) |reserved| {
        if (eql(u8, reserved, request.Name)) return error.InvalidNetworkName;
    }
    const map: std.json.ObjectMap = switch (request.Labels) {
        .null => .empty,
        .object => |obj| obj,
        else => return error.InvalidNetworkLabel,
    };
    if (map.count() > 128) return error.TooManyLabels;
    for (map.keys(), map.values()) |key, value| {
        if (key.len == 0 or std.mem.findAny(u8, key, "=\x00\r\n") != null or
            value != .string or std.mem.findScalar(u8, value.string, 0) != null)
            return error.InvalidNetworkLabel;
    }
    const project = if (map.contains(prefix ++ "project")) try label(map, prefix ++ "project") else "";
    if (project.len == 0) {
        try labels.validate(map);
    } else if (project.len > 63 or (try label(map, prefix ++ "network")).len == 0)
        return error.UnsupportedNetwork;
    var out = std.Io.Writer.fixed(&result.metadata);
    try std.json.Stringify.value(std.json.Value{ .object = map }, .{}, &out);
    result.metadata_len = out.buffered().len;
    result.length = request.Name.len;
    @memcpy(result.network[0..result.length], request.Name);
    result.project_len = project.len;
    @memcpy(result.project[0..project.len], project);
    return result;
}

// Service labels have already passed Stored.create's container-name check.
// A Docker endpoint never supplies a native Wick owner or access grant.
pub fn service(self: *const Bridge, input: ?std.json.Value, config: ?std.json.Value, container: Str) !Str {
    const value = input orelse return error.MissingNetworkLabel;
    if (value != .object) return error.InvalidNetworkLabel;
    const project = try label(value.object, prefix ++ "project");
    if (!self.shared() and !eql(u8, project, self.project[0..self.project_len])) return error.ForeignNetwork;
    const alias = try label(value.object, prefix ++ "service");
    const endpoint = try self.managedEndpoint(config);
    const aliases = endpoint.object.get("Aliases") orelse return error.MissingEndpoint;
    if (aliases != .array or aliases.array.items.len < 2) return error.UnsupportedAlias;
    for (aliases.array.items[0..2], [_]Str{ container, alias }) |item, expected| {
        if (item != .string or !eql(u8, item.string, expected)) return error.UnsupportedAlias;
    }
    try checkFields(endpoint, true);
    return alias;
}

fn managedEndpoint(self: *const Bridge, config: ?std.json.Value) !std.json.Value {
    const value = config orelse return error.MissingEndpoint;
    if (value != .object) return error.InvalidEndpoint;
    const endpoints = value.object.get("EndpointsConfig") orelse return error.MissingEndpoint;
    if (endpoints != .object or endpoints.object.count() != 1) return error.InvalidEndpoint;
    const key = endpoints.object.keys()[0];
    if (!self.matches(key)) return error.MissingEndpoint;
    return single(key, config);
}

fn single(key: Str, config: ?std.json.Value) !std.json.Value {
    const settings = config orelse return error.MissingEndpoint;
    if (settings != .object or settings.object.count() != 1) return error.InvalidEndpoint;
    const endpoints = settings.object.get("EndpointsConfig") orelse return error.MissingEndpoint;
    if (endpoints != .object or endpoints.object.count() != 1) return error.InvalidEndpoint;
    const endpoint = endpoints.object.get(key) orelse return error.MissingEndpoint;
    if (endpoint != .object) return error.InvalidEndpoint;
    return endpoint;
}

// Docker CLI 29.10.2 emits null, empty and zero defaults beside IPAMConfig.
fn checkFields(endpoint: std.json.Value, aliases: bool) !void {
    for (endpoint.object.keys(), endpoint.object.values()) |key, field| {
        if ((aliases and eql(u8, key, "Aliases")) or eql(u8, key, "IPAMConfig")) continue;
        switch (field) {
            .null => {},
            .string => if (field.string.len != 0) return error.UnsupportedEndpoint,
            .integer => if (field.integer != 0) return error.UnsupportedEndpoint,
            else => return error.UnsupportedEndpoint,
        }
    }
}

// Docker CLI 29.10.2 sends an empty EndpointsConfig for --network NAME.
pub fn endpointAlias(self: *const Bridge, direct: bool, input: ?std.json.Value, config: ?std.json.Value, container: Str) !Str {
    if (!direct) return self.service(input, config, container);
    if (!self.shared() and !self.attachable) return error.UnsupportedEndpoint;
    if (!standalone(config)) {
        const ep = try self.managedEndpoint(config);
        try checkFields(ep, true);
    }
    return container;
}

pub fn endpointAliases(self: *const Bridge, config: ?std.json.Value, service_labels: bool) !discovery.Aliases {
    var result: discovery.Aliases = .{};
    if (standalone(config)) return result;
    const endpoint = try self.managedEndpoint(config);
    const list = endpoint.object.get("Aliases") orelse return result;
    if (list == .null) return result;
    const skip: usize = if (service_labels) 2 else 0;
    if (list != .array or list.array.items.len < skip or
        list.array.items.len > discovery.aliases_max + skip) return error.UnsupportedAlias;
    for (list.array.items[skip..]) |item| {
        if (item != .string) return error.UnsupportedAlias;
        try result.append(item.string);
    }
    return result;
}

pub fn requested(self: *const Bridge, config: ?std.json.Value) !u32 {
    if (standalone(config)) return 0;
    const ep = try self.managedEndpoint(config);
    const info = ep.object.get("IPAMConfig") orelse return 0;
    if (info == .null) return 0;
    if (info != .object or info.object.count() != 1) return error.UnsupportedIPAM;
    const ip = info.object.get("IPv4Address") orelse return error.InvalidIPv4Address;
    if (ip != .string or self.subnet == null) return error.StaticAddressNeedsSubnet;
    return ipv4.parse(ip.string);
}

// Docker CLI 29.10.2 may include an empty endpoint for the default mode.
pub fn validateImplicit(mode: Str, config: ?std.json.Value) !void {
    if (standalone(config)) return;
    const ep = try single(if (mode.len == 0) "default" else mode, config);
    try checkFields(ep, false);
    if (ep.object.get("IPAMConfig")) |info| if (info != .null) return error.StaticAddressNeedsSubnet;
}

fn standalone(config: ?std.json.Value) bool {
    const value = config orelse return true;
    if (value != .object or value.object.count() != 1) return false;
    const endpoints = value.object.get("EndpointsConfig") orelse return false;
    return endpoints == .object and endpoints.object.count() == 0;
}

// Only user-created bridges survive engine shutdown. Revalidate the original
// bounded request on restore, before the first container can reserve a slot.
const Store = @import("../images/image.zig").Store;
const filename = "network-v1";
const request_max = 16384;

fn save(self: *const Bridge, store: Store, body: Str) !void {
    var file = try store.dir.createFileAtomic(store.io, filename, .{
        .replace = false,
        .permissions = .fromMode(0o600),
    });
    defer file.deinit(store.io);
    try file.file.writeStreamingAll(store.io, &self.id);
    try file.file.writeStreamingAll(store.io, body);
    try file.link(store.io);
}

pub fn restore(store: Store) !Bridge {
    const file = store.dir.openFile(store.io, filename, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return .{};
        return err;
    };
    defer file.close(store.io);
    var bytes: [64 + request_max + 1]u8 = undefined;
    const size = try file.readPositionalAll(store.io, &bytes, 0);
    if (size <= 64 or size == bytes.len) return error.InvalidNetwork;
    var nonce: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&nonce, bytes[0..64]);
    const parsed = try std.json.parseFromSlice(Create, store.allocator, bytes[64..size], .{});
    defer parsed.deinit();
    var bridge = try configure(parsed.value, nonce);
    bridge.created_ns = (try file.stat(store.io)).mtime.nanoseconds;
    if (!bridge.shared()) return error.InvalidNetwork;
    return bridge;
}

fn busy(pool: *const Pool) bool {
    if (pool.preparing() != null) return true;
    for (pool.all()) |slot| {
        if (slot.state != .empty and slot.detached.private) return true;
    }
    return false;
}

// Native bridges exist while slots reserve their lanes. Derive views
// from active members on the lifecycle worker, never from Docker labels.
const Native = struct {
    slot: *const Server,
    lane: u3,

    fn bridge(self: Native) Bridge {
        const detached = &self.slot.detached;
        const owner = detached.identity.networkOwner().?;
        const bit = @as(u8, 1) << self.lane;
        var buf: [wire.network_max]u8 = undefined;
        var key = owner.networkName(&buf);
        if (owner.layout.len != 0) {
            var names = std.mem.splitScalar(u8, owner.layout, ',');
            for (0..@as(usize, self.lane) + 1) |_| key = names.next().?;
        }
        const subnet = if (detached.endpoints[self.lane]) |ep| ep.pool else null;
        var view = Bridge{
            .reservations = detached.reservations[self.lane],
            .auxiliary = detached.auxiliary.lanes[self.lane],
            .lane = self.lane,
            .internal = owner.internal & bit != 0,
            .attachable = owner.attachable & bit != 0,
            .subnet = subnet,
            .id = ipv4.networkId(key, subnet orelse ipv4.lanePool(self.lane)),
            .length = key.len,
        };
        @memcpy(view.network[0..key.len], key);
        view.binding_default = detached.binding_defaults[self.lane];
        const data = detached.network_labels.lanes[self.lane];
        const encoded = if (data.len == 0) "{}" else data;
        view.metadata_len = encoded.len;
        @memcpy(view.metadata[0..encoded.len], encoded);
        return view;
    }
};

fn nativeViews(pool: *const Pool) [8]?Native {
    var views: [8]?Native = @splat(null);
    for (pool.all()) |slot| {
        if (slot.state == .empty or slot.state == .exited or !slot.detached.private) continue;
        const owner = slot.detached.identity.networkOwner() orelse continue;
        var bits = owner.membership;
        while (bits != 0) : (bits &= bits - 1) {
            const lane: u3 = @intCast(@ctz(bits));
            if (views[lane] == null or views[lane].?.slot.detached.identity.joined)
                views[lane] = .{ .slot = slot, .lane = lane };
        }
    }
    return views;
}

pub fn joinNative(pool: *const Pool, key: Str, identity: *wire.Identity) !?Bridge {
    for (nativeViews(pool)) |item| {
        const view = item orelse continue;
        const bridge = view.bridge();
        if (!bridge.matches(key)) continue;
        if (!bridge.attachable) return error.UnsupportedEndpoint;
        const owner = view.slot.detached.identity.networkOwner().?;
        identity.* = try wire.Identity.join(owner, bridge.name(), @as(u8, 1) << view.lane);
        return bridge;
    }
    return null;
}

fn listNative(pool: *const Pool, request: Server.Request, fd: i32) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const query = try labels.Query.parseFor(arena.allocator(), request.path, .networks);
    if (query.all) return error.UnsupportedListFilter;
    const bytes = try arena.allocator().alloc(u8, 16 * 1024 + 8 * (labels.bytes_max + @import("Auxiliary.zig").bytes_max) + pool.all().len * 8 * 256);
    var out = std.Io.Writer.fixed(bytes);
    try out.writeByte('[');
    var first = true;
    for (nativeViews(pool)) |item| {
        const view = item orelse continue;
        const bridge = view.bridge();
        const stored = labels.Stored{ .json = bridge.metadata[0..bridge.metadata_len] };
        if (!query.extra.matchesNetwork(bridge.name(), &bridge.id) or !try query.matches(stored, .{})) continue;
        if (!first) try out.writeByte(',');
        first = false;
        try bridge.writeView(pool, &out);
    }
    try out.writeByte(']');
    return Server.respond(fd, "200 OK", out.buffered());
}

pub fn handle(self: *Bridge, server: *Server, request: Server.Request, fd: i32, path: Str) !void {
    const pool = server.pool.?;
    if (eql(u8, request.method, "GET") and self.length == 0) {
        if (eql(u8, path, "/networks")) return listNative(pool, request, fd);
        if (std.mem.cutPrefix(u8, path, "/networks/")) |key| {
            for (nativeViews(pool)) |item| {
                const view = item orelse continue;
                const bridge = view.bridge();
                if (bridge.matches(key)) return bridge.describe(pool, fd, false);
            }
        }
    }
    return self.dispatch(server, request, fd, path);
}

fn dispatch(self: *Bridge, server: *Server, request: Server.Request, fd: i32, path: Str) !void {
    const pool = server.pool.?;
    const get = eql(u8, request.method, "GET");
    if (get and eql(u8, path, "/networks")) {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const query = try labels.Query.parseFor(arena.allocator(), request.path, .networks);
        if (query.all) return error.UnsupportedListFilter;
        const stored = labels.Stored{ .json = self.metadata[0..self.metadata_len] };
        if (self.length == 0 or !query.extra.matchesNetwork(self.name(), &self.id) or !try query.matches(stored, .{}))
            return Server.respond(fd, "200 OK", "[]");
        return self.describe(pool, fd, true);
    }
    if (eql(u8, path, "/networks/create") and eql(u8, request.method, "POST")) {
        if (self.length != 0 or busy(pool))
            return Server.respond(fd, "409 Conflict", "{\"message\":\"Wick bridge already reserved\"}");
        if (request.body.len > request_max) return error.InvalidNetwork;
        const parsed = std.json.parseFromSlice(Create, std.heap.smp_allocator, request.body, .{}) catch
            return Server.respond(fd, "400 Bad Request", "{\"message\":\"invalid network request\"}");
        defer parsed.deinit();
        var nonce: [32]u8 = undefined;
        const store = server.image_store orelse return error.MissingStore;
        try store.io.randomSecure(&nonce);
        var candidate = configure(parsed.value, nonce) catch
            return Server.respond(fd, "400 Bad Request", "{\"message\":\"unsupported network configuration\"}");
        candidate.created_ns = std.Io.Clock.real.now(store.io).nanoseconds;
        if (candidate.shared()) try candidate.save(store, request.body);
        self.* = candidate;
        var buffer: [128]u8 = undefined;
        return Server.respond(fd, "201 Created", try std.fmt.bufPrint(&buffer, "{{\"Id\":\"{s}\",\"Warning\":\"\"}}", .{&self.id}));
    }
    const key = std.mem.cutPrefix(u8, path, "/networks/") orelse return error.InvalidNetworkName;
    if (!self.matches(key)) return Server.respond(fd, "404 Not Found", "{\"message\":\"network not found\"}");
    if (get) return self.describe(pool, fd, false);
    if (!eql(u8, request.method, "DELETE") or request.path.len != path.len)
        return error.UnsupportedNetwork;
    if (busy(pool)) return Server.respond(fd, "409 Conflict", "{\"message\":\"network in use\"}");
    try self.remove(server.image_store orelse return error.MissingStore);
    return Server.respond(fd, "204 No Content", "");
}

fn remove(self: *Bridge, store: Store) !void {
    if (self.shared()) try store.dir.deleteFile(store.io, filename);
    self.* = .{};
}

pub fn prune(self: *Bridge, pool: *const Pool, store: Store, fd: i32, filter: @import("../engine/prune.zig").Filter) !void {
    if (self.length == 0 or busy(pool) or !filter.accepts(self.created_ns))
        return Server.respond(fd, "200 OK", "{\"NetworksDeleted\":[]}");
    var bytes: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(.{ .NetworksDeleted = [_]Str{self.name()} }, .{}, &out);
    try self.remove(store);
    return Server.respond(fd, "200 OK", out.buffered());
}

const Members = struct {
    pool: *const Pool,
    lane: u3,
    pub fn jsonStringify(self: Members, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        for (self.pool.all()) |slot| {
            if (slot.state != .running or !slot.detached.private) continue;
            if (slot.detached.identity.membership & (@as(u8, 1) << self.lane) == 0) continue;
            const ip = if (slot.detached.endpoints[self.lane]) |ep| ipv4.bytes(ep.ip) else discovery.endpoint(slot.index, self.lane);
            var buffer: [18]u8 = undefined;
            const address = std.fmt.bufPrint(&buffer, "{d}.{d}.{d}.{d}/{d}", .{ ip[0], ip[1], ip[2], ip[3], if (slot.detached.endpoints[self.lane]) |ep| ep.pool.prefix else @as(u8, 22) }) catch unreachable;
            try writer.objectField(&slot.identity);
            try writer.write(.{
                .Name = slot.detached.name[0..slot.detached.name_len],
                .IPv4Address = address,
            });
        }
        try writer.endObject();
    }
};

fn describe(self: *const Bridge, pool: *const Pool, fd: i32, list: bool) !void {
    const bytes = try std.heap.smp_allocator.alloc(u8, 8192 + self.auxiliaryView().json.len + pool.all().len * 256);
    defer std.heap.smp_allocator.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    if (list) try out.writeByte('[');
    try self.writeView(pool, &out);
    if (list) try out.writeByte(']');
    return Server.respond(fd, "200 OK", out.buffered());
}

fn writeView(self: *const Bridge, pool: *const Pool, out: *std.Io.Writer) !void {
    const range = self.subnet orelse ipv4.lanePool(self.lane);
    const stored = labels.Stored{ .json = self.metadata[0..self.metadata_len] };
    var cidr: [18]u8 = undefined;
    var gateway: [15]u8 = undefined;
    var dynamic: [18]u8 = undefined;
    // Moby API v1.57.0 types/network/ipam.go IPAMConfig.
    const config = .{
        .Subnet = range.cidrText(&cidr),
        .Gateway = ipv4.text(&gateway, range.gateway),
        .IPRange = if (self.reservations.dynamic) |r| try r.cidrText(&dynamic) else null,
        .AuxiliaryAddresses = if (self.auxiliaryView().json.len == 0) null else self.auxiliaryView(),
    };
    try std.json.Stringify.value(.{
        .Id = &self.id,
        .Name = self.name(),
        .Driver = "bridge",
        .Scope = "local",
        .Internal = self.internal,
        .Attachable = self.attachable,
        .EnableIPv4 = true,
        .EnableIPv6 = false,
        .Options = if (self.binding_default) |address| .{ .@"com.docker.network.bridge.host_binding_ipv4" = address.text() } else null,
        .Labels = stored.view(.{}),
        .IPAM = .{ .Driver = "default", .Config = .{config} },
        .Containers = Members{ .pool = pool, .lane = self.lane },
    }, .{ .emit_null_optional_fields = false }, out);
}

test "Compose bridge binds one project and rejects unsupported network settings" {
    const t = std.testing;
    const parsed = try std.json.parseFromSlice(Create, t.allocator,
        \\{"Name":"trial_default","Labels":{"com.docker.compose.project":"trial",
        \\"com.docker.compose.network":"default"}}
    , .{});
    defer parsed.deinit();
    var input = parsed.value;
    const nonce: [32]u8 = @splat(1);
    const bridge = try configure(input, nonce);
    try t.expect(bridge.matches("trial_default"));
    try t.expect(bridge.matches(&bridge.id));
    try t.expect(!bridge.matches("trial"));
    try t.expect(!bridge.matches(&@as([64]u8, @splat('a'))));
    input.Internal = true;
    try t.expectError(error.UnsupportedNetwork, configure(input, nonce));
    input.Internal = false;
    input.Name = "wick";
    try t.expectError(error.InvalidNetworkName, configure(input, nonce));
    input.Name = "local-dev";
    input.Driver = "overlay";
    try t.expectError(error.UnsupportedNetwork, configure(input, nonce));
    input.Driver = "bridge";
    input.EnableIPv6 = true;
    try t.expectError(error.UnsupportedNetwork, configure(input, nonce));
}

test "endpoints must match the project, service and single managed network" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const network = try std.json.parseFromSliceLeaky(Create, a,
        \\{"Name":"dev","Labels":{"com.docker.compose.project":"trial",
        \\"com.docker.compose.network":"default"}}
    , .{});
    const bridge = try configure(network, @splat(2));
    const tags = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"com.docker.compose.project":"trial","com.docker.compose.service":"api"}
    , .{});
    const endpoint = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"EndpointsConfig":{"dev":{"Aliases":["trial-api-1","api"]}}}
    , .{});
    const other = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"com.docker.compose.project":"other","com.docker.compose.service":"api"}
    , .{});
    try t.expectEqualStrings("api", try bridge.service(tags, endpoint, "trial-api-1"));
    const declared = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"EndpointsConfig\":{\"dev\":{\"Aliases\":[\"trial-api-1\",\"api\",\"web\"]}}}", .{});
    try t.expectEqualStrings("api", try bridge.service(tags, declared, "trial-api-1"));
    const extras = try bridge.endpointAliases(declared, true);
    try t.expectEqualStrings("web", extras.slice());

    try t.expectError(error.ForeignNetwork, bridge.service(other, endpoint, "trial-api-1"));
    try t.expectError(error.UnsupportedAlias, bridge.service(tags, endpoint, "trial-api-2"));
    try t.expectError(error.MissingEndpoint, bridge.service(tags, null, "trial-api-1"));
    const custom = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"EndpointsConfig":{"dev":{"Aliases":["trial-api-1","api"],"IPAddress":"10.74.0.2"}}}
    , .{});
    try t.expectError(error.UnsupportedEndpoint, bridge.service(tags, custom, "trial-api-1"));
}

test "shared bridge round trips through a bounded store and rejects invalid records" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    const body =
        \\{"Name":"team","IPAM":{"Driver":"default","Options":{},"Config":[]},"Options":{}}
    ;
    const parsed = try std.json.parseFromSlice(Create, t.allocator, body, .{});
    defer parsed.deinit();
    const bridge = try configure(parsed.value, @splat(7));
    try t.expect(bridge.shared());
    try t.expect(!bridge.matches("team-dev"));
    try t.expectEqualStrings("app", try bridge.endpointAlias(true, null, null, "app"));
    try bridge.save(store, body);
    const restored = try restore(store);
    try t.expectEqualStrings("team", restored.name());
    try t.expectEqualStrings(&bridge.id, &restored.id);
    try tmp.dir.writeFile(t.io, .{ .sub_path = filename, .data = "short" });
    try t.expectError(error.InvalidNetwork, restore(store));
    try tmp.dir.writeFile(t.io, .{ .sub_path = filename, .data = &@as([request_max + 65]u8, @splat(0)) });
    try t.expectError(error.InvalidNetwork, restore(store));
    var invalid = parsed.value;
    invalid.IPAM.?.Driver = "custom";
    try t.expectError(error.UnsupportedNetwork, configure(invalid, @splat(0)));
}

test "network list filters combine labels, IDs and names without accepting container fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const query = try labels.Query.parseFor(arena.allocator(),
        \\?filters={"name":["^team$"],"id":{"abc":true},"label":["env=test"]}
    , .networks);
    try t.expect(query.extra.matchesNetwork("team", "abcdef"));
    try t.expect(!query.extra.matchesNetwork("team-dev", "abcdef"));
    try t.expect(!query.extra.matchesNetwork("team", "123abc"));
    try t.expectError(error.UnknownField, labels.Query.parseFor(arena.allocator(),
        \\?filters={"status":["running"]}
    , .networks));
}

test "implicit Docker endpoint admits defaults but no static address" {
    const t = std.testing;
    const empty = try std.json.parseFromSlice(std.json.Value, t.allocator,
        \\{"EndpointsConfig":{"default":{"IPAMConfig":null,"Links":null,"Aliases":null,"GwPriority":0,"IPAddress":""}}}
    , .{});
    defer empty.deinit();
    try validateImplicit("default", empty.value);
    try t.expectError(error.MissingEndpoint, validateImplicit("none", empty.value));
    const fixed = try std.json.parseFromSlice(std.json.Value, t.allocator,
        \\{"EndpointsConfig":{"default":{"IPAMConfig":{"IPv4Address":"172.20.0.2"}}}}
    , .{});
    defer fixed.deinit();
    try t.expectError(error.StaticAddressNeedsSubnet, validateImplicit("default", fixed.value));
}

test "named Docker bridge accepts explicit aliases alongside IPAM and rejects default aliases" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bridge = try configure(.{ .Name = "test-net" }, @splat(3));
    const config = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"EndpointsConfig\":{\"test-net\":{\"Aliases\":[\"alpha\",\"beta\"],\"IPAMConfig\":null}}}", .{});
    try t.expectEqualStrings("app", try bridge.endpointAlias(true, null, config, "app"));
    const aliases = try bridge.endpointAliases(config, false);
    try t.expectEqualStrings("alpha\x00beta", aliases.slice());
    try t.expectError(error.UnsupportedEndpoint, validateImplicit("test-net", config));
    const by_id = try std.fmt.allocPrint(a, "{{\"EndpointsConfig\":{{\"{s}\":{{\"Aliases\":[\"alpha\"]}}}}}}", .{&bridge.id});
    const id_config = try std.json.parseFromSliceLeaky(std.json.Value, a, by_id, .{});
    const id_aliases = try bridge.endpointAliases(id_config, false);
    try t.expectEqualStrings("alpha", id_aliases.slice());
}

test "native network inspection includes only attached running endpoints on each lane" {
    const t = std.testing;
    var server = Server{ .listener = -1, .number = '1' };
    // Safety: Pool.init initializes both slot records before enumeration.
    var pool: Pool = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    const owner = wire.Owner{
        .project = "demo",
        .service = "web",
        .hash = &@as([64]u8, @splat('a')),
        .network = "demo_web",
        .layout = "demo_web,demo_db",
        .membership = 3,
        .attachable = 2,
        .internal = 2,
    };
    server.detached.identity = try wire.Identity.init(owner, "demo-web-1");
    server.state = .running;
    server.detached.private = true;
    const peer = pool.records[1];
    peer.detached.identity = try wire.Identity.join(owner, "demo_db", 2);
    peer.state = .running;
    peer.identity = @splat('b');
    peer.detached.private = true;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const subnet = try ipv4.Pool.init("172.29.0.0/24", null);
    server.detached.endpoints[1] = .{ .pool = subnet, .ip = subnet.network + 7 };
    peer.detached.endpoints[1] = .{ .pool = subnet, .ip = subnet.network + 8 };
    var maps: @import("NetworkLabels.zig").Wire = @splat(null);
    maps[1] = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"com.docker.compose.project":"demo","com.docker.compose.network":"db","tier":"private"}
    , .{});
    server.detached.binding_defaults[1] = .loopback;
    try server.detached.network_labels.save(owner, maps);
    defer server.detached.network_labels.clear();
    server.detached.reservations[1].dynamic = try ipv4.Range.init(subnet, "172.29.0.64/26");
    try server.detached.auxiliary.inherit(1, .{ .json = "{\"router\":\"172.29.0.65\"}" });
    defer server.detached.auxiliary.clear();
    const filter = try labels.Query.parseFor(a,
        \\?filters={"label":["tier=private","com.docker.compose.network=db"]}
    , .networks);
    const views = nativeViews(&pool);
    for (0..2) |i| {
        const view = views[i].?.bridge();
        var data = std.Io.Writer.Allocating.init(a);
        try view.writeView(&pool, &data.writer);
        const result = try std.json.parseFromSliceLeaky(std.json.Value, a, data.written(), .{});
        try t.expectEqual(i == 1, try filter.matches(.{ .json = view.metadata[0..view.metadata_len] }, .{}));
        if (i == 1) {
            const options = result.object.get("Options").?.object;
            try t.expectEqualStrings("127.0.0.1", options.get(@import("publish.zig").binding_key).?.string);
        } else try t.expect(!result.object.contains("Options"));
        const metadata = result.object.get("Labels").?.object;
        try t.expectEqual(i == 1, metadata.contains("tier"));
        if (i == 1) try t.expectEqualStrings("private", metadata.get("tier").?.string);
        try t.expectEqual(i == 1, result.object.get("Attachable").?.bool);
        try t.expectEqual(i == 1, result.object.get("Internal").?.bool);
        const members = result.object.get("Containers").?.object;
        try t.expectEqual(i + 1, members.count());
        try t.expectEqual(i == 1, view.subnet != null);
        const row = result.object.get("IPAM").?.object.get("Config").?.array.items[0].object;
        try t.expectEqual(i == 1, row.contains("AuxiliaryAddresses"));
        try t.expectEqual(i == 1, row.contains("IPRange"));
        if (i == 1) {
            try t.expectEqualStrings("172.29.0.64/26", row.get("IPRange").?.string);
            try t.expectEqualStrings("172.29.0.65", row.get("AuxiliaryAddresses").?.object.get("router").?.string);
        }
        if (i == 1) try t.expectEqualStrings("172.29.0.8/24", members.get(&peer.identity).?.object.get("IPv4Address").?.string);
    }
    server.state = .empty;
    try t.expect(nativeViews(&pool)[0] == null);
    try t.expectEqualStrings("demo_db", nativeViews(&pool)[1].?.bridge().name());
    peer.state = .exited;
    try t.expect(nativeViews(&pool)[1] == null);
}

test "network create persists IPAM reservations and publishes them after restore" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    const body =
        \\{"Name":"lab","Attachable":true,"Options":{"com.docker.network.bridge.host_binding_ipv4":"127.0.0.1"},
        \\"IPAM":{"Config":[{"Subnet":"172.27.0.0/24","IPRange":"172.27.0.64/28",
        \\"AuxiliaryAddresses":{"router":"172.27.0.64","db":"172.27.0.72"}}]}}
    ;
    {
        const input = try std.json.parseFromSlice(Create, t.allocator, body, .{});
        defer input.deinit();
        const b = try configure(input.value, @splat(5));
        try b.save(store, body);
    }
    const b = try restore(store);
    try t.expect(b.attachable);
    try t.expectEqual(publish.Address.loopback, b.binding_default.?);
    try t.expectEqual(2, b.reservations.count);
    const pool = b.subnet.?;
    try t.expectEqual(try ipv4.parse("172.27.0.65"), try pool.nextIn(b.reservations.dynamic, b.reservations.addresses[0..2]));
    try t.expectEqualStrings("{\"router\":\"172.27.0.64\",\"db\":\"172.27.0.72\"}", b.auxiliaryView().json);
}

test "bridge rejects bad IPAM and unknown network options from Engine clients" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Str{
        "{\"Subnet\":\"172.27.0.0/24\",\"IPRange\":\"172.28.0.0/26\"}",
        "{\"Subnet\":\"172.27.0.0/24\",\"AuxiliaryAddresses\":{\"a\":\"172.27.0.1\"}}",
        "{\"Subnet\":\"172.27.0.0/24\",\"AuxiliaryAddresses\":{\"a\":\"172.27.0.2\",\"b\":\"172.27.0.2\"}}",
        "{\"Subnet\":\"172.27.0.0/24\",\"AuxiliaryAddresses\":[]}",
    }) |raw| {
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        if (configure(.{ .Name = "lab", .IPAM = .{ .Config = &.{row} } }, @splat(0))) |_| return error.AcceptedInvalidIPAM else |_| {}
    }
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"unsupported\":\"1\"}", .{});
    try t.expectError(error.UnsupportedNetwork, configure(.{ .Name = "lab", .Options = bad }, @splat(0)));
}
