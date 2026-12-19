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
const Str = []const u8;
const eql = std.mem.eql;
const prefix = "com.docker.compose.";

id: [64]u8 = undefined,
network: [wire.network_max]u8 = undefined,
length: usize = 0,
project: [63]u8 = undefined,
project_len: usize = 0,
metadata: [labels.bytes_max]u8 = undefined,
metadata_len: usize = 0,

pub fn name(self: *const Bridge) Str {
    return self.network[0..self.length];
}

fn matches(self: *const Bridge, key: Str) bool {
    if (self.length == 0) return false;
    return eql(u8, self.name(), key) or eql(u8, &self.id, key);
}

const Create = struct {
    Name: Str,
    Driver: Str = "",
    Scope: Str = "",
    IPAM: ?std.json.Value = null,
    Internal: bool = false,
    Attachable: bool = false,
    Ingress: bool = false,
    ConfigOnly: bool = false,
    ConfigFrom: ?std.json.Value = null,
    Options: ?std.json.Value = null,
    EnableIPv6: ?bool = null,
    EnableIPv4: ?bool = null,
    Labels: std.json.Value,
};

fn label(map: std.json.ObjectMap, key: Str) !Str {
    const value = map.get(key) orelse return error.MissingNetworkLabel;
    if (value != .string or value.string.len == 0) return error.InvalidNetworkLabel;
    return value.string;
}

fn configure(request: Create, nonce: [32]u8) !Bridge {
    if ((request.Driver.len != 0 and !eql(u8, request.Driver, "bridge")) or
        (request.Scope.len != 0 and !eql(u8, request.Scope, "local")) or
        request.IPAM != null or request.Internal or request.Attachable or request.Ingress or
        request.ConfigOnly or request.ConfigFrom != null or request.Options != null or
        (request.EnableIPv6 orelse false) or !(request.EnableIPv4 orelse true))
        return error.UnsupportedNetwork;
    try wire.validateNetwork(request.Name);
    for ([_]Str{ "none", "host", "default", "bridge", "wick", "wick-local", "create" }) |reserved| {
        if (eql(u8, reserved, request.Name)) return error.InvalidNetworkName;
    }
    if (request.Labels != .object) return error.InvalidNetworkLabel;
    const map = request.Labels.object;
    if (map.count() > 128) return error.TooManyLabels;
    for (map.keys(), map.values()) |key, value| {
        if (key.len == 0 or std.mem.findAny(u8, key, "=\x00\r\n") != null or
            value != .string or std.mem.findScalar(u8, value.string, 0) != null)
            return error.InvalidNetworkLabel;
    }
    const project = try label(map, prefix ++ "project");
    if (project.len > 63 or !eql(u8, try label(map, prefix ++ "network"), "default"))
        return error.UnsupportedNetwork;
    var result = Bridge{ .id = std.fmt.bytesToHex(nonce, .lower) };
    var out = std.Io.Writer.fixed(&result.metadata);
    try std.json.Stringify.value(request.Labels, .{}, &out);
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
    if (!eql(u8, project, self.project[0..self.project_len])) return error.ForeignNetwork;
    const alias = try label(value.object, prefix ++ "service");
    const settings = config orelse return error.MissingEndpoint;
    if (settings != .object or settings.object.count() != 1) return error.InvalidEndpoint;
    const endpoints = settings.object.get("EndpointsConfig") orelse return error.MissingEndpoint;
    if (endpoints != .object or endpoints.object.count() != 1) return error.InvalidEndpoint;
    const endpoint = endpoints.object.get(self.name()) orelse return error.MissingEndpoint;
    if (endpoint != .object) return error.InvalidEndpoint;
    const aliases = endpoint.object.get("Aliases") orelse return error.MissingEndpoint;
    if (aliases != .array or aliases.array.items.len != 2) return error.UnsupportedAlias;
    for (aliases.array.items, [_]Str{ container, alias }) |item, expected| {
        if (item != .string or !eql(u8, item.string, expected)) return error.UnsupportedAlias;
    }
    for (endpoint.object.keys(), endpoint.object.values()) |key, field| {
        if (eql(u8, key, "Aliases")) continue;
        switch (field) {
            .null => {},
            .string => if (field.string.len != 0) return error.UnsupportedEndpoint,
            .integer => if (field.integer != 0) return error.UnsupportedEndpoint,
            else => return error.UnsupportedEndpoint,
        }
    }
    return alias;
}

fn busy(pool: *const Pool) bool {
    if (pool.preparing() != null) return true;
    for (pool.all()) |slot| {
        if (slot.state != .empty and slot.detached.private) return true;
    }
    return false;
}

pub fn handle(self: *Bridge, server: *Server, request: Server.Request, fd: i32, path: Str) !void {
    const pool = server.pool.?;
    const get = eql(u8, request.method, "GET");
    if (get and eql(u8, path, "/networks")) {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const query = try labels.Query.parse(arena.allocator(), request.path);
        if (query.all) return error.UnsupportedListFilter;
        const stored = labels.Stored{ .json = self.metadata[0..self.metadata_len] };
        if (self.length == 0 or !try query.matches(stored, .{}))
            return Server.respond(fd, "200 OK", "[]");
        return self.describe(pool, fd, true);
    }
    if (eql(u8, path, "/networks/create") and eql(u8, request.method, "POST")) {
        if (self.length != 0 or busy(pool))
            return Server.respond(fd, "409 Conflict", "{\"message\":\"Wick bridge already reserved\"}");
        const parsed = try std.json.parseFromSlice(Create, std.heap.smp_allocator, request.body, .{});
        defer parsed.deinit();
        var nonce: [32]u8 = undefined;
        const store = server.image_store orelse return error.MissingStore;
        try store.io.randomSecure(&nonce);
        self.* = try configure(parsed.value, nonce);
        var buffer: [128]u8 = undefined;
        return Server.respond(fd, "201 Created", try std.fmt.bufPrint(&buffer, "{{\"Id\":\"{s}\",\"Warning\":\"\"}}", .{&self.id}));
    }
    const key = std.mem.cutPrefix(u8, path, "/networks/") orelse return error.InvalidNetworkName;
    if (!self.matches(key)) return Server.respond(fd, "404 Not Found", "{\"message\":\"network not found\"}");
    if (get) return self.describe(pool, fd, false);
    if (!eql(u8, request.method, "DELETE") or request.path.len != path.len)
        return error.UnsupportedNetwork;
    if (busy(pool)) return Server.respond(fd, "409 Conflict", "{\"message\":\"network in use\"}");
    self.* = .{};
    return Server.respond(fd, "204 No Content", "");
}

const Members = struct {
    pool: *const Pool,
    pub fn jsonStringify(self: Members, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        for (self.pool.all()) |slot| {
            if (slot.state != .running or !slot.detached.private) continue;
            const ip = discovery.addresses[slot.index];
            var buffer: [18]u8 = undefined;
            const address = std.fmt.bufPrint(&buffer, "{d}.{d}.{d}.{d}/22", .{ ip[0], ip[1], ip[2], ip[3] }) catch unreachable;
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
    const bytes = try std.heap.smp_allocator.alloc(u8, 8192 + pool.all().len * 256);
    defer std.heap.smp_allocator.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    const stored = labels.Stored{ .json = self.metadata[0..self.metadata_len] };
    if (list) try out.writeByte('[');
    try std.json.Stringify.value(.{
        .Id = &self.id,
        .Name = self.name(),
        .Driver = "bridge",
        .Scope = "local",
        .EnableIPv4 = true,
        .EnableIPv6 = false,
        .Labels = stored.view(.{}),
        .IPAM = .{ .Driver = "default", .Config = .{.{ .Subnet = "10.74.0.0/22", .Gateway = "10.74.0.1" }} },
        .Containers = Members{ .pool = pool },
    }, .{}, &out);
    if (list) try out.writeByte(']');
    return Server.respond(fd, "200 OK", out.buffered());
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
    try t.expectError(error.ForeignNetwork, bridge.service(other, endpoint, "trial-api-1"));
    try t.expectError(error.UnsupportedAlias, bridge.service(tags, endpoint, "trial-api-2"));
    try t.expectError(error.MissingEndpoint, bridge.service(tags, null, "trial-api-1"));
    const custom = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"EndpointsConfig":{"dev":{"Aliases":["trial-api-1","api"],"IPAddress":"10.74.0.2"}}}
    , .{});
    try t.expectError(error.UnsupportedEndpoint, bridge.service(tags, custom, "trial-api-1"));
}
