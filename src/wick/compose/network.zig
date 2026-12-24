// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md extra_hosts and networks, 06-networks.md default, external and name.
const std = @import("std");
const hosts = @import("../network/extra_hosts.zig");
const wire = @import("wire.zig");
const Str = []const u8;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

pub const Declaration = struct { name: ?Str = null, external: bool = false };

pub fn declared(value: Value) !Declaration {
    if (value != .object or value.object.count() != 1) return error.UnsupportedNetworks;
    const network = value.object.get("default") orelse return error.UnsupportedNetworks;
    if (network == .null) return .{};
    if (network != .object) return error.UnsupportedNetworks;
    var result = Declaration{};
    for (network.object.keys(), network.object.values()) |key, field| {
        if (std.mem.eql(u8, key, "name")) {
            if (field != .string) return error.InvalidNetworkName;
            try wire.validateNetwork(field.string);
            result.name = field.string;
        } else if (std.mem.eql(u8, key, "external")) {
            if (field != .string) return error.UnsupportedNetworks;
            if (std.ascii.eqlIgnoreCase(field.string, "true")) {
                result.external = true;
            } else if (!std.ascii.eqlIgnoreCase(field.string, "false")) return error.UnsupportedNetworks;
        } else return error.UnsupportedNetworks;
    }
    return result;
}

pub fn mode(project: Map, snapshot: wire.Snapshot, name: Str) !Str {
    if (name.len == 0) return "none";
    if (snapshot.shared_network) |shared| {
        if (std.mem.eql(u8, name, shared)) return shared;
        return error.NetworkInUse;
    }
    if (external(project)) return error.ExternalNetworkNotFound;
    return "wick";
}

fn external(project: Map) bool {
    const networks = project.get("networks") orelse return false;
    const field = networks.object.get("default").?.object.get("external") orelse return false;
    return field.bool;
}

pub fn membership(value: Value) !void {
    switch (value) {
        .array => |list| {
            if (list.items.len != 1 or list.items[0] != .string or
                !std.mem.eql(u8, list.items[0].string, "default")) return error.UnsupportedNetworks;
        },
        .object => |map| {
            if (map.count() != 1) return error.UnsupportedNetworks;
            const item = map.get("default") orelse return error.UnsupportedNetworks;
            if (item != .null and (item != .object or item.object.count() != 0))
                return error.UnsupportedNetworks;
        },
        else => return error.UnsupportedNetworks,
    }
}

pub fn projectName(project: Map) Str {
    const networks = project.get("networks") orelse return "";
    return networks.object.get("default").?.object.get("name").?.string;
}

pub fn normalize(arena: Allocator, value: Value) !Value {
    var entries = std.json.Array.init(arena);
    switch (value) {
        .array => |list| for (list.items) |item| {
            if (item != .string) return error.InvalidExtraHost;
            try append(arena, &entries, try hosts.Entry.parse(item.string));
        },
        .object => |map| for (map.keys(), map.values()) |key, item| {
            const addresses: []const Value = if (item == .array) item.array.items else &.{item};
            for (addresses) |address| {
                if (address != .string) return error.InvalidHostAddress;
                try append(arena, &entries, try hosts.Entry.init(key, address.string));
            }
        },
        else => return error.InvalidExtraHost,
    }
    std.mem.sort(Value, entries.items, {}, less);
    return .{ .array = entries };
}

fn append(arena: Allocator, entries: *std.json.Array, entry: hosts.Entry) !void {
    if (entries.items.len == hosts.count_max) return error.TooManyExtraHosts;
    const text = try std.fmt.allocPrint(arena, "{s}={s}", .{ entry.name, entry.address });
    try entries.append(.{ .string = text });
}

fn less(_: void, a: Value, b: Value) bool {
    return std.mem.lessThan(u8, a.string, b.string);
}

pub fn engineHosts(arena: Allocator, service: Map) ![]const Str {
    const value = service.get("extra_hosts") orelse return &.{};
    const entries = try arena.alloc(Str, value.array.items.len);
    for (value.array.items, entries) |item, *entry| {
        const text = try arena.dupe(u8, item.string);
        text[std.mem.findScalar(u8, text, '=').?] = ':';
        entry.* = text;
    }
    var scratch: [hosts.bytes_max]u8 = undefined;
    _ = try hosts.render(entries, service.contains("networks"), &scratch);
    return entries;
}
