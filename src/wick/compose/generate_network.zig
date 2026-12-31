// Moby API v1.57.0 types/network/endpoint.go EndpointSettings and
// Compose spec 2109aa20 05-services.md networks, 06-networks.md ipam.
const std = @import("std");
const ipam = @import("../network/ipam.zig");
const A = std.mem.Allocator;
const Map = std.json.ObjectMap;
const Str = []const u8;

fn text(map: Map, key: Str) !?Str {
    const v = map.get(key) orelse return null;
    if (v == .null) return null;
    if (v != .string) return error.InvalidSnapshot;
    return if (v.string.len == 0) null else v.string;
}

// Native inspection includes the effective DNS aliases on each lane.
fn serviceAlias(a: A, endpoint: Map, member: *Map, service: Str) !void {
    const aliases = endpoint.get("Aliases") orelse return;
    if (aliases != .array) return;
    for (aliases.array.items) |alias| {
        if (alias != .string) return error.InvalidSnapshot;
        if (std.ascii.eqlIgnoreCase(alias.string, service)) return;
    }
    try member.put(a, "use_service_name_alias", .{ .bool = false });
}

const wire = @import("wire.zig");
const meta = @import("../network/NetworkLabels.zig");

fn laneBit(owner: wire.Owner, name: Str) u8 {
    var buffer: [wire.network_max]u8 = undefined;
    if (owner.layout.len == 0) return @intFromBool(std.mem.eql(u8, name, owner.networkName(&buffer)));
    var names = std.mem.splitScalar(u8, owner.layout, ',');
    var bit: u8 = 1;
    while (names.next()) |key| : (bit <<= 1) {
        if (std.mem.eql(u8, name, key)) return bit;
    }
    return 0;
}

fn logicalName(a: A, owner: wire.Owner, name: Str, endpoint: Map, definition: *Map) !Str {
    const bit = laneBit(owner, name);
    if (owner.internal & bit != 0) try definition.put(a, "internal", .{ .bool = true });
    if (owner.attachable & bit != 0) try definition.put(a, "attachable", .{ .bool = true });
    if (try text(endpoint, "WickBindingDefault")) |ip| {
        const ports = @import("../network/publish.zig");
        _ = try ports.Address.parseIp(ip);
        var options: Map = .empty;
        try options.put(a, ports.binding_key, .{ .string = ip });
        try definition.put(a, "driver_opts", .{ .object = options });
    }
    const labels = endpoint.get("WickNetworkLabels") orelse return name;
    if (labels == .null) return name;
    if (labels != .object or owner.membership & bit == 0) return error.InvalidSnapshot;
    const key = try meta.validate(labels.object, owner.project);
    const generated = try std.fmt.allocPrint(a, "{s}_{s}", .{ owner.project, key });
    if (!std.mem.eql(u8, generated, name)) try definition.put(a, "name", .{ .string = name });
    var user: Map = .empty;
    for (try @import("config_hash.zig").sortedKeys(a, labels.object)) |label| {
        if (std.mem.startsWith(u8, label, "com.docker.compose.")) continue;
        try user.put(a, label, labels.object.get(label).?);
    }
    if (user.count() != 0) try definition.put(a, "labels", .{ .object = user });
    return key;
}

pub fn restore(a: A, networks: *Map, name: Str, endpoint: Map, member: *Map, native: ?wire.Owner) !Str {
    var definition: Map = .empty;
    var key = name;
    if (native) |owner| {
        key = try logicalName(a, owner, name, endpoint, &definition);
        try settings(a, endpoint, member, &definition, owner);
    }
    const next = std.json.Value{ .object = definition };
    if (networks.get(key)) |previous| {
        const before = try std.json.Stringify.valueAlloc(a, previous, .{});
        const after = try std.json.Stringify.valueAlloc(a, next, .{});
        if (!std.mem.eql(u8, before, after)) return error.ConflictingNetworkDefinition;
    } else try networks.put(a, key, next);
    return key;
}

fn settings(a: A, endpoint: Map, member: *Map, network: *Map, owner: wire.Owner) !void {
    if (owner.one_off_service == null) try serviceAlias(a, endpoint, member, owner.service);
    if (endpoint.get("GwPriority")) |priority| {
        if (priority != .integer) return error.InvalidSnapshot;
        if (priority.integer != 0) try member.put(a, "gw_priority", priority);
    }
    // Wick reports only user-specified MACs. Never infer a requested
    // address from IPAddress, which changes as replicas start and stop.
    if (try text(endpoint, "MacAddress")) |mac| {
        _ = try @import("../network/interfaces.zig").parse(mac);
        try member.put(a, "mac_address", .{ .string = mac });
    }
    if (endpoint.get("DriverOpts")) |opts| {
        if (opts != .null and opts != .object) return error.InvalidSnapshot;
        if (opts == .object) {
            if (try text(opts.object, "com.docker.network.endpoint.ifname")) |name| {
                try @import("../network/interfaces.zig").check(name);
                try member.put(a, "interface_name", .{ .string = name });
            }
        }
    }
    const pool = try addressPool(a, endpoint, network);
    const config = endpoint.get("IPAMConfig") orelse return;
    if (config == .null) return;
    if (config != .object) return error.InvalidSnapshot;
    if (try text(config.object, "IPv4Address")) |ip| {
        const subnet = pool orelse return error.StaticAddressNeedsSubnet;
        try subnet.check(try ipam.parse(ip));
        try member.put(a, "ipv4_address", .{ .string = ip });
    }
    if (config.object.get("LinkLocalIPs")) |list| {
        if (list == .null) return;
        if (list != .array) return error.InvalidSnapshot;
        try member.put(a, "link_local_ips", list);
        try @import("network_addresses.zig").membership(member);
    }
}

fn addressPool(a: A, endpoint: Map, network: *Map) !?ipam.Pool {
    const gw = try text(endpoint, "Gateway") orelse return null;
    const prefix = endpoint.get("IPPrefixLen") orelse return null;
    if (prefix != .integer or prefix.integer < 8 or prefix.integer > 30) return error.InvalidSubnet;
    const gateway = try ipam.parse(gw);
    var pool = ipam.Pool{ .network = 0, .prefix = @intCast(prefix.integer), .gateway = gateway };
    pool.network = gateway & pool.mask();
    try pool.validate();
    var buffer: [18]u8 = undefined;
    var row: Map = .empty;
    try row.put(a, "subnet", .{ .string = try a.dupe(u8, pool.cidrText(&buffer)) });
    try row.put(a, "gateway", .{ .string = gw });
    if (try text(endpoint, "WickIPRange")) |range| {
        _ = try ipam.Range.init(pool, range);
        try row.put(a, "ip_range", .{ .string = range });
    }
    if (endpoint.get("WickAuxAddresses")) |aux| {
        if (aux != .null) {
            try row.put(a, "aux_addresses", aux);
            _ = try ipam.constraints(pool, row);
        }
    }
    var rows = std.json.Array.init(a);
    try rows.append(.{ .object = row });
    var config: Map = .empty;
    try config.put(a, "config", .{ .array = rows });
    try network.put(a, "ipam", .{ .object = config });
    return pool;
}
