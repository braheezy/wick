// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187,
// 05-services.md extra_hosts and networks, 06-networks.md default, driver, external and name.
const std = @import("std");
const hosts = @import("../network/extra_hosts.zig");
const wire = @import("wire.zig");
const Str = []const u8;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

const Diagnostic = @import("../compat/Diagnostic.zig").Location;
pub const Definitions = std.StringHashMapUnmanaged(Declaration);
const ipam = @import("../network/ipam.zig");
fn pool(value: Value) !?ipam.Pool {
    if (value != .object) return error.UnsupportedIPAM;
    for (value.object.keys(), value.object.values()) |key, v| {
        if (std.mem.eql(u8, key, "config")) continue;
        if (std.mem.eql(u8, key, "driver") and v == .string and std.mem.eql(u8, v.string, "default")) continue;
        return error.UnsupportedIPAM;
    }
    const rows = value.object.get("config") orelse return null;
    if (rows != .array or rows.array.items.len != 1) return error.UnsupportedIPAM;
    return try ipam.config(rows.array.items[0], true);
}
const Declaration = struct { ipam_value: ?Value = null, name: ?Str = null, external: bool = false, driver: ?Str = null };

fn declaration(network: Value, field_name: *Str) !Declaration {
    if (network == .null) return .{};
    if (network != .object) return error.ExpectedNetworkMapping;
    var result = Declaration{};
    for (network.object.keys(), network.object.values()) |key, field| {
        field_name.* = key;
        if (std.mem.eql(u8, key, "name")) {
            if (field != .string) return error.InvalidNetworkName;
            try wire.validateNetwork(field.string);
            result.name = field.string;
        } else if (std.mem.eql(u8, key, "external")) {
            if (field != .string) return error.InvalidExternalNetwork;
            if (std.ascii.eqlIgnoreCase(field.string, "true")) {
                result.external = true;
            } else if (!std.ascii.eqlIgnoreCase(field.string, "false")) return error.InvalidExternalNetwork;
        } else if (std.mem.eql(u8, key, "ipam")) {
            _ = try pool(field);
            result.ipam_value = field;
        } else if (std.mem.eql(u8, key, "driver")) {
            if (field != .string or !std.mem.eql(u8, field.string, "bridge")) return error.UnsupportedNetworkDriver;
            result.driver = field.string;
        } else if (!std.mem.startsWith(u8, key, "x-")) return error.UnsupportedNetworkField;
    }
    return result;
}

pub fn declared(arena: Allocator, value: Value, location: *Diagnostic) !Definitions {
    if (value != .object) return error.ExpectedNetworkMapping;
    var definitions: Definitions = .empty;
    for (value.object.keys(), value.object.values()) |key, entry| {
        try wire.validateNetwork(key);
        var field: Str = "";
        const spec = declaration(entry, &field) catch |err| {
            const dot = if (field.len != 0) "." else "";
            location.field = try std.fmt.allocPrint(arena, "networks.{s}{s}{s}", .{ key, dot, field });
            return err;
        };
        try definitions.put(arena, key, spec);
    }
    return definitions;
}

fn definition(arena: Allocator, project: Str, key: Str, spec: Declaration, normalize_defaults: bool) !Value {
    const id = spec.name orelse if (spec.external) key else try std.fmt.allocPrint(arena, "{s}_{s}", .{ project, key });
    try wire.validateNetwork(id);
    var config: Map = .empty;
    if (normalize_defaults or spec.name != null) try config.put(arena, "name", .{ .string = id });
    if (spec.driver) |driver| try config.put(arena, "driver", .{ .string = driver });
    if (spec.external) try config.put(arena, "external", .{ .bool = true });
    if (spec.external and spec.ipam_value != null) return error.UnsupportedIPAM;
    try config.put(arena, "ipam", spec.ipam_value orelse .{ .object = .empty });
    return .{ .object = config };
}

pub fn collect(arena: Allocator, used: *Map, definitions: Definitions, project: Str, service: Map, behavior: @import("model.zig").LoadBehavior) !void {
    if (service.contains("network_mode")) return;
    const memberships = service.get("networks") orelse return;
    for (memberships.object.keys()) |key| {
        if (used.contains(key)) continue;
        const spec = definitions.get(key) orelse blk: {
            if (behavior.normalize_defaults and std.mem.eql(u8, key, "default")) break :blk Declaration{};
            if (behavior.check_consistency) return error.UndefinedNetwork;
            continue;
        };
        try used.put(arena, key, try definition(arena, project, key, spec, behavior.normalize_defaults));
    }
}

pub fn mode(project: Map, snapshot: wire.Snapshot, name: Str, service: Map) !Str {
    if (service.get("network_mode")) |explicit| return explicit.string;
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
    for (networks.object.values()) |config| {
        if (config.object.contains("external")) return true;
    }
    return false;
}

pub fn membership(arena: Allocator, value: Value) !Value {
    var map: Map = .empty;
    switch (value) {
        .array => |list| for (list.items) |item| {
            if (item != .string) return error.InvalidNetworkName;
            try wire.validateNetwork(item.string);
            try map.put(arena, item.string, .null);
        },
        .object => |obj| {
            for (obj.keys(), obj.values()) |key, item| {
                try wire.validateNetwork(key);
                _ = try requestedAddress(item);
            }
            map = obj;
        },
        else => return error.ExpectedNetworkMembership,
    }
    return .{ .object = map };
}

fn requestedAddress(item: Value) !u32 {
    if (item == .null) return 0;
    if (item != .object) return error.UnsupportedNetworkAttachmentOptions;
    for (item.object.keys(), item.object.values()) |key, value| {
        if (std.mem.eql(u8, key, "aliases")) {
            _ = try aliasValues(value);
        } else if (!std.mem.eql(u8, key, "ipv4_address")) {
            return error.UnsupportedNetworkAttachmentOptions;
        }
    }
    const ip = item.object.get("ipv4_address") orelse return 0;
    if (ip != .string) return error.InvalidIPv4Address;
    return ipam.parse(ip.string);
}

fn aliasValues(value: Value) !@import("../network/discovery.zig").Aliases {
    const dns = @import("../network/discovery.zig");
    var aliases: dns.Aliases = .{};
    if (value != .array or value.array.items.len > dns.aliases_max)
        return error.UnsupportedAlias;
    for (value.array.items) |item| {
        if (item != .string) return error.UnsupportedAlias;
        try aliases.append(item.string);
    }
    return aliases;
}

// The current guest DNS transport applies aliases to every attached bridge.
// Reject configured aliases on multi-bridge services until they are lane-scoped.
pub fn declaredAliases(arena: Allocator, service: Map) ![]const Str {
    const members = service.get("networks") orelse return &.{};
    var list: std.ArrayList(Str) = .empty;
    for (members.object.values()) |member| {
        if (member != .object) continue;
        const value = member.object.get("aliases") orelse continue;
        const valid_aliases = try aliasValues(value);
        if (valid_aliases.count == 0) continue;
        if (members.object.count() != 1) return error.UnsupportedNetworkAttachmentOptions;
        for (value.array.items) |item| try list.append(arena, item.string);
    }
    return list.items;
}

fn assignment(arena: Allocator, project: Map, key: Str, service: Map, config: Value) !?ipam.Request {
    const subnet = try pool(config.object.get("ipam").?);
    const wanted = try requestedAddress(service.get("networks").?.object.get(key) orelse return error.UndefinedNetwork);
    const range = subnet orelse {
        if (wanted != 0) return error.StaticAddressNeedsSubnet;
        return null;
    };
    var reserved: std.ArrayList(u32) = .empty;
    for (project.get("services").?.object.values()) |svc| {
        const nets = svc.object.get("networks") orelse continue;
        const ip = try requestedAddress(nets.object.get(key) orelse continue);
        if (ip == 0) continue;
        try range.check(ip);
        if (std.mem.indexOfScalar(u32, reserved.items, ip) != null) return error.DuplicateIPAddress;
        try reserved.append(arena, ip);
    }
    return .{ .pool = range, .ip = wanted, .reserved = reserved.items };
}

pub const Attachment = struct {
    aliases: []const Str = &.{},
    allocation: ?ipam.Request = null,
    primary: Str,
    layout: Str = "",
    membership: u8 = 1,
    pub fn hashInto(self: Attachment, hash: *std.crypto.hash.sha2.Sha256, named: bool) void {
        if (named) hash.update(self.primary);
        if (self.allocation) |req| {
            hash.update("ipam-v1");
            hash.update(&ipam.bytes(req.pool.network));
            hash.update(&.{req.pool.prefix});
            hash.update(&ipam.bytes(req.pool.gateway));
            hash.update(&ipam.bytes(req.ip));
        }
        if (self.layout.len != 0) {
            hash.update("\x00bridges\x00");
            hash.update(self.layout);
            hash.update(&.{self.membership});
        }
    }

    pub fn validate(self: Attachment, snapshot: wire.Snapshot, named: bool) !void {
        if (named and !snapshot.named_networks) return error.NamedNetworkUnavailable;
        if (self.allocation != null and !snapshot.ipv4_ipam) return error.UnsupportedIPAM;
    }
    pub fn custom(self: Attachment, project: Str) bool {
        return self.layout.len != 0 or self.primary.len != project.len + "_default".len or
            !std.mem.startsWith(u8, self.primary, project) or !std.mem.endsWith(u8, self.primary, "_default");
    }
};

pub fn attachment(arena: Allocator, project: Map, service: Map, multi_bridge: bool) !Attachment {
    const members = service.get("networks") orelse return .{ .primary = "" };
    const networks = project.get("networks").?.object;
    const aliases = try declaredAliases(arena, service);
    if (networks.count() == 1) return .{ .primary = projectName(project), .aliases = aliases, .allocation = try assignment(arena, project, networks.keys()[0], service, networks.values()[0]) };
    if (!multi_bridge) return error.MultipleBridgeNetworksUnsupported;
    if (networks.count() > 8) return error.TooManyNetworks;
    if (external(project)) return error.UnsupportedExternalNetwork;
    var names: [8]Str = undefined;
    var bits: u8 = 0;
    for (networks.keys(), networks.values(), 0..) |key, config, i| {
        if (try pool(config.object.get("ipam").?) != null or try requestedAddress(members.object.get(key) orelse .null) != 0) return error.UnsupportedIPAM;
        names[i] = config.object.get("name").?.string;
        for (names[0..i]) |prev| if (std.mem.eql(u8, prev, names[i])) return error.DuplicateNetworkName;
        if (members.object.contains(key)) bits |= @as(u8, 1) << @intCast(i);
    }
    if (bits == 0) return error.UndefinedNetwork;
    return .{ .primary = names[@ctz(bits)], .aliases = aliases, .membership = bits, .layout = try std.mem.join(arena, ",", names[0..networks.count()]) };
}

pub fn projectName(project: Map) Str {
    const networks = project.get("networks") orelse return "";
    return networks.object.values()[0].object.get("name").?.string;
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
