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
const address_options = @import("network_addresses.zig");
pub const linkLocal = address_options.local;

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
// Moby API v1.57.0 types/network/network.go CreateOptions.Options,
// Compose v5.8.1 pkg/compose/create.go endpoint settings.
const binding_key = @import("../network/publish.zig").binding_key;
const interface_key = "com.docker.network.endpoint.ifname";

fn driverOption(options: Value, key: Str) !Str {
    if (options != .object or options.object.count() != 1) return error.UnsupportedNetworkDriverOption;
    const field = options.object.get(key) orelse return error.UnsupportedNetworkDriverOption;
    if (field != .string or field.string.len == 0) return error.UnsupportedNetworkDriverOption;
    return field.string;
}

fn endpointName(item: Map) !?Str {
    const direct = item.get("interface_name");
    if (direct) |name| {
        if (name != .string) return error.InvalidInterfaceName;
        try @import("../network/interfaces.zig").check(name.string);
    }
    const opts = item.get("driver_opts") orelse return if (direct) |name| name.string else null;
    const name = try driverOption(opts, interface_key);
    try @import("../network/interfaces.zig").check(name);
    if (direct) |other| {
        if (!std.mem.eql(u8, name, other.string)) return error.ConflictingInterfaceName;
    }
    return name;
}

pub fn bindingAddress(project: Map, link: Attachment) !Str {
    const networks = project.get("networks") orelse return "";
    const lane = link.gateway_lane orelse @as(u3, @intCast(@ctz(link.membership)));
    if (lane >= networks.object.count()) return error.UndefinedNetwork;
    const config = networks.object.values()[lane].object;
    const opts = config.get("driver_opts") orelse return "";
    return driverOption(opts, binding_key);
}

const Declaration = struct { internal: bool = false, attachable: bool = false, driver_opts: ?Value = null, labels: ?Value = null, ipv4: ?bool = null, ipv6: ?bool = null, ipam_value: ?Value = null, name: ?Str = null, external: bool = false, driver: ?Str = null };

fn networkBool(value: Value) !bool {
    return @import("yaml_scalar.zig").boolean(value) orelse error.InvalidNetworkBoolean;
}

fn setExternal(result: *Declaration, network: Map, field: Value) !void {
    if (field != .object) {
        result.external = networkBool(field) catch return error.InvalidExternalNetwork;
        return;
    }
    if (try @import("resource_metadata.zig").legacyName(network, field.object)) |name| result.name = name;
    result.external = true;
}

fn declaration(arena: Allocator, network: Value, field_name: *Str, launch: bool) !Declaration {
    if (network == .null) return .{};
    if (network != .object) return error.ExpectedNetworkMapping;
    var result = Declaration{};
    for (network.object.keys(), network.object.values()) |key, field| {
        field_name.* = key;
        if (std.mem.eql(u8, key, "name")) {
            if (field != .string) return error.InvalidNetworkName;
            result.name = field.string;
        } else if (std.mem.eql(u8, key, "external")) {
            try setExternal(&result, network.object, field);
        } else if (std.mem.eql(u8, key, "labels")) {
            var normalized: Map = .empty;
            try @import("labels.zig").resource(arena, network.object, &normalized);
            result.labels = normalized.get("labels");
        } else if (std.mem.eql(u8, key, "enable_ipv4")) {
            result.ipv4 = try networkBool(field);
        } else if (std.mem.eql(u8, key, "enable_ipv6")) {
            result.ipv6 = try networkBool(field);
        } else if (std.mem.eql(u8, key, "internal")) {
            result.internal = try networkBool(field);
        } else if (std.mem.eql(u8, key, "attachable")) {
            result.attachable = try networkBool(field);
        } else if (std.mem.eql(u8, key, "ipam")) {
            result.ipam_value = try address_options.normalize(field, launch);
        } else if (std.mem.eql(u8, key, "driver_opts")) {
            if (!try address_options.options(field)) continue;
            if (launch) _ = try @import("../network/publish.zig").Address.parseIp(try driverOption(field, binding_key));
            result.driver_opts = field;
        } else if (std.mem.eql(u8, key, "driver")) {
            if (field != .string or (launch and !std.mem.eql(u8, field.string, "bridge"))) return error.UnsupportedNetworkDriver;
            if (field.string.len != 0) result.driver = field.string;
        } else if (!std.mem.startsWith(u8, key, "x-")) return error.UnsupportedNetworkField;
    }
    return result;
}

pub fn declared(arena: Allocator, value: Value, location: *Diagnostic, scope: @import("scope.zig").Scope) !Definitions {
    if (value != .object) return error.ExpectedNetworkMapping;
    var definitions: Definitions = .empty;
    for (value.object.keys(), value.object.values()) |key, entry| {
        try wire.validateNetwork(key);
        var field: Str = "";
        const spec = declaration(arena, entry, &field, scope == .launch) catch |err| {
            const dot = if (field.len != 0) "." else "";
            location.field = try std.fmt.allocPrint(arena, "networks.{s}{s}{s}", .{ key, dot, field });
            return err;
        };
        if (scope != .config) {
            if (spec.name) |name| try wire.validateNetwork(name);
        }
        try definitions.put(arena, key, spec);
    }
    return definitions;
}

fn definition(arena: Allocator, project: Str, key: Str, spec: Declaration, normalize_defaults: bool) !Value {
    const id = spec.name orelse if (spec.external) key else try std.fmt.allocPrint(arena, "{s}_{s}", .{ project, key });
    if (spec.name == null) try wire.validateNetwork(id);
    var config: Map = .empty;
    if (id.len != 0 and (normalize_defaults or spec.name != null)) try config.put(arena, "name", .{ .string = id });
    if (spec.driver) |driver| try config.put(arena, "driver", .{ .string = driver });
    if (spec.driver_opts) |opts| {
        if (spec.external) return error.InvalidExternalNetwork;
        try config.put(arena, "driver_opts", opts);
    }
    if (spec.external) try config.put(arena, "external", .{ .bool = true });
    if (spec.internal) try config.put(arena, "internal", .{ .bool = true });
    if (spec.attachable) try config.put(arena, "attachable", .{ .bool = true });
    if (spec.ipv4) |enabled| try config.put(arena, "enable_ipv4", .{ .bool = enabled });
    if (spec.ipv6) |enabled| try config.put(arena, "enable_ipv6", .{ .bool = enabled });
    if (spec.labels) |labels| {
        if (spec.external) return error.InvalidExternalNetwork;
        try config.put(arena, "labels", labels);
    }
    if (spec.external and spec.ipam_value != null) return error.UnsupportedIPAM;
    try config.put(arena, "ipam", spec.ipam_value orelse .{ .object = .empty });
    return .{ .object = config };
}

pub fn collectAll(arena: Allocator, used: *Map, definitions: Definitions, project: Str, defaults: bool) !void {
    const keys = try arena.alloc(Str, definitions.count());
    var iterator = definitions.keyIterator();
    for (keys) |*key| key.* = iterator.next().?.*;
    std.mem.sort(Str, keys, {}, struct {
        fn less(_: void, a: Str, b: Str) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (keys) |key| {
        if (!used.contains(key)) try used.put(arena, key, try definition(arena, project, key, definitions.get(key).?, defaults));
    }
}

pub fn collect(arena: Allocator, used: *Map, definitions: Definitions, project: Str, service: Map, behavior: @import("model.zig").LoadBehavior) !void {
    if (service.contains("network_mode")) return;
    const memberships = service.get("networks") orelse return;
    for (memberships.object.keys()) |key| {
        if (behavior.launch) {
            const item = memberships.object.get(key).?;
            if (item == .object and item.object.contains("ipv6_address")) return error.UnsupportedIPv6Address;
        }
        if (used.contains(key)) continue;
        const spec = definitions.get(key) orelse blk: {
            if (behavior.normalize_defaults and std.mem.eql(u8, key, "default")) break :blk Declaration{};
            if (behavior.check_consistency) return error.UndefinedNetwork;
            continue;
        };
        if (behavior.launch) {
            if (((spec.internal or spec.attachable) and spec.external) or !(spec.ipv4 orelse true) or (spec.ipv6 orelse false)) return error.UnsupportedNetworkField;
            if (spec.ipam_value) |config| _ = try pool(config);
        }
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

pub fn membership(arena: Allocator, value: Value, launch: bool) !Value {
    var map: Map = .empty;
    switch (value) {
        .array => |list| for (list.items) |item| {
            if (item != .string) return error.InvalidNetworkName;
            try wire.validateNetwork(item.string);
            try map.put(arena, item.string, .null);
        },
        .object => |obj| {
            for (obj.keys(), obj.values()) |key, *item| {
                try wire.validateNetwork(key);
                if (item.* == .object) {
                    try normalizeEndpoint(arena, &item.object, launch);
                    if (item.object.get("driver_opts")) |opts| {
                        if (!try address_options.options(opts)) _ = item.object.orderedRemove("driver_opts");
                    }
                    try normalizePriorities(&item.object);
                    if (item.object.getPtr("use_service_name_alias")) |alias| {
                        const enable = try networkBool(alias.*);
                        alias.* = .{ .bool = enable };
                    }
                }
                _ = try validateAddress(item.*, launch);
            }
            map = obj;
        },
        else => return error.ExpectedNetworkMembership,
    }
    return .{ .object = map };
}

// compose-go v2.17.0 types.ServiceNetworkConfig omits empty fields.
// Address and alias syntax is checked when preparing a real attachment.
fn normalizeEndpoint(arena: Allocator, member: *Map, launch: bool) !void {
    @import("resource_metadata.zig").removeExtensions(member);
    for ([_]Str{ "ipv4_address", "ipv6_address", "mac_address", "interface_name" }) |key| {
        const field = member.get(key) orelse continue;
        if (field != .string) return error.ExpectedString;
        if (field.string.len == 0) _ = member.orderedRemove(key);
    }
    for ([_]Str{ "aliases", "link_local_ips" }) |field| {
        const list = member.getPtr(field) orelse continue;
        if (list.* != .array) return error.ExpectedSequence;
        try @import("merge.zig").uniqueList(arena, &list.array, field);
        if (list.array.items.len == 0) _ = member.orderedRemove(field);
    }
    if (launch) try address_options.membership(member);
}

fn normalizePriorities(options: *Map) !void {
    for ([_]Str{ "priority", "gw_priority" }) |key| {
        const value = options.getPtr(key) orelse continue;
        if (value.* != .string) return error.InvalidNetworkPriority;
        const priority = try std.fmt.parseInt(i64, value.string, 10);
        if (priority == 0) {
            _ = options.orderedRemove(key);
        } else value.* = .{ .integer = priority };
    }
}

fn requestedAddress(item: Value) !u32 {
    return validateAddress(item, true);
}

fn validateAddress(item: Value, launch: bool) !u32 {
    if (item == .null) return 0;
    if (item != .object) return error.UnsupportedNetworkAttachmentOptions;
    if (launch) _ = try endpointName(item.object);
    if (item.object.get("interface_name")) |name| {
        if (name != .string) return error.InvalidInterfaceName;
    }
    for (item.object.keys(), item.object.values()) |key, value| {
        if (std.mem.eql(u8, key, "priority") or std.mem.eql(u8, key, "gw_priority")) continue;
        if (std.mem.eql(u8, key, "use_service_name_alias") or std.mem.eql(u8, key, "ipv6_address") or std.mem.eql(u8, key, "link_local_ips")) continue;
        if (std.mem.eql(u8, key, "mac_address")) {
            if (value != .string) return error.InvalidMacAddress;
            if (launch) _ = try @import("../network/interfaces.zig").parse(value.string);
            continue;
        }
        if (std.mem.eql(u8, key, "interface_name") or std.mem.eql(u8, key, "driver_opts")) continue;
        if (std.mem.eql(u8, key, "aliases")) {
            if (launch) _ = try aliasValues(value);
        } else if (!std.mem.eql(u8, key, "ipv4_address")) {
            return error.UnsupportedNetworkAttachmentOptions;
        }
    }
    const ip = item.object.get("ipv4_address") orelse return 0;
    if (ip != .string) return error.InvalidIPv4Address;
    return if (launch) ipam.parse(ip.string) else 0;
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

// Compose spec 2109aa20, 05-services.md networks.aliases and
// use_service_name_alias. Use final project order after priority sorting.
pub const AliasPlan = struct {
    disable: bool = false,
    names: []const Str = &.{},
};

const Labels = struct {
    const Entry = struct { name: Str, bits: u8 };
    const dns = @import("../network/discovery.zig");
    // Safety: add initializes each entry before increasing count.
    entries: [dns.extra_names_max]Entry = undefined,
    count: usize = 0,

    fn add(self: *Labels, name: Str, bits: u8) !void {
        for (self.entries[0..self.count]) |*entry| {
            if (std.ascii.eqlIgnoreCase(name, entry.name)) {
                entry.bits |= bits;
                return;
            }
        }
        if (self.count == self.entries.len) return error.TooManyAliases;
        self.entries[self.count] = .{ .name = name, .bits = bits };
        self.count += 1;
    }

    fn render(self: *const Labels, arena: Allocator, attached: u8, supported: bool) ![]const Str {
        const result = try arena.alloc(Str, self.count);
        for (self.entries[0..self.count], result) |entry, *out| {
            if (entry.bits == attached) {
                out.* = entry.name;
            } else {
                if (!supported) return error.ScopedAliasesUnavailable;
                out.* = try std.fmt.allocPrint(arena, "{x:0>2}:{s}", .{ entry.bits, entry.name });
            }
        }
        return result;
    }
};

pub fn aliasPlan(arena: Allocator, project: Map, service: Map, name: Str, attached: u8, snapshot: wire.Snapshot) !AliasPlan {
    const members = service.get("networks") orelse return .{};
    var labels: Labels = .{};
    var automatic: u8 = 0;
    for (project.get("networks").?.object.keys(), 0..) |key, index| {
        const item = members.object.get(key) orelse continue;
        if (index >= 8) return error.TooManyNetworks;
        const bit = @as(u8, 1) << @intCast(index);
        const enabled = if (item == .object) item.object.get("use_service_name_alias") else null;
        if (enabled == null or enabled.?.bool) automatic |= bit;
        if (item != .object) continue;
        const aliases = item.object.get("aliases") orelse continue;
        _ = try aliasValues(aliases);
        for (aliases.array.items) |alias| try labels.add(alias.string, bit);
    }
    if (labels.count > Labels.dns.aliases_max) return error.TooManyAliases;
    if (automatic != attached) {
        if (!snapshot.service_alias_control) return error.ServiceAliasControlUnavailable;
        if (automatic != 0) try labels.add(name, automatic);
    }
    return .{ .disable = automatic != attached, .names = try labels.render(arena, attached, snapshot.scoped_aliases) };
}

fn assignment(arena: Allocator, project: Map, key: Str, service: Map, config: Value) !?ipam.Request {
    const subnet = try pool(config.object.get("ipam").?);
    const wanted = try requestedAddress(service.get("networks").?.object.get(key) orelse return error.UndefinedNetwork);
    const range = subnet orelse {
        if (wanted != 0) return error.StaticAddressNeedsSubnet;
        return null;
    };
    const row = config.object.get("ipam").?.object.get("config").?.array.items[0].object;
    var bounds = try ipam.constraints(range, row);
    const services = project.get("services").?.object.values();
    for (services) |svc| {
        const ip = try staticAddress(svc.object, key);
        if (ip != 0) try bounds.reserve(range, ip);
    }
    // pre_start jobs run sequentially before their parent is created.
    // Keep dynamic peers off their addresses even when they launch first.
    const permanent = bounds.count;
    for (services) |svc| {
        const hooks = svc.object.get("pre_start") orelse continue;
        const parent = try staticAddress(svc.object, key);
        for (hooks.array.items) |hook| {
            if (hook.object.contains("network_mode")) continue;
            const ip = try staticAddress(hook.object, key);
            if (ip == 0 or ip == parent) continue;
            if (std.mem.indexOfScalar(u32, bounds.addresses[permanent..bounds.count], ip) != null) continue;
            try bounds.reserve(range, ip);
        }
    }
    const reserved = try arena.dupe(u32, bounds.addresses[0..bounds.count]);
    std.mem.sort(u32, reserved, {}, std.sort.asc(u32));
    return .{ .pool = range, .ip = wanted, .reserved = reserved, .dynamic = bounds.dynamic };
}

fn staticAddress(service: Map, key: Str) !u32 {
    const nets = service.get("networks") orelse return 0;
    return requestedAddress(nets.object.get(key) orelse return 0);
}

pub fn bindingDefaults(project: Map, service: Map) !?@import("../network/publish.zig").Defaults {
    const ports = @import("../network/publish.zig");
    const members = service.get("networks") orelse return null;
    const networks = project.get("networks").?.object;
    var result: ports.Defaults = @splat(null);
    if (networks.count() > result.len) return error.TooManyNetworks;
    var found = false;
    for (networks.keys(), networks.values(), 0..) |key, config, lane| {
        if (!members.object.contains(key) or config.object.contains("external")) continue;
        const opts = config.object.get("driver_opts") orelse continue;
        result[lane] = try ports.Address.parseIp(try driverOption(opts, binding_key));
        found = true;
    }
    return if (found) result else null;
}

pub fn networkLabels(a: Allocator, project: Map, service: Map) !?@import("../network/NetworkLabels.zig").Wire {
    const meta = @import("../network/NetworkLabels.zig");
    const members = service.get("networks") orelse return null;
    const networks = project.get("networks").?.object;
    const name = project.get("name").?.string;
    var result: meta.Wire = @splat(null);
    if (networks.count() > result.len) return error.TooManyNetworks;
    for (networks.keys(), networks.values(), 0..) |key, config, lane| {
        if (!members.object.contains(key) or config.object.contains("external")) continue;
        var map: Map = .empty;
        if (config.object.get("labels")) |user| {
            try @import("../container/labels.zig").validate(user.object);
            for (try @import("config_hash.zig").sortedKeys(a, user.object)) |label|
                try map.put(a, label, user.object.get(label).?);
        }
        try map.put(a, meta.network_key, .{ .string = key });
        try map.put(a, meta.project_key, .{ .string = name });
        try map.put(a, meta.version_key, .{ .string = "5.8.1" });
        _ = try meta.validate(map, name);
        result[lane] = .{ .object = map };
    }
    return result;
}

pub fn auxiliaryAddresses(a: Allocator, project: Map, link: Attachment) !?@import("../network/Auxiliary.zig").Wire {
    const aux = @import("../network/Auxiliary.zig");
    var result: aux.Wire = @splat(null);
    const networks = project.get("networks") orelse return null;
    var found = false;
    for (link.requests(), 0..) |entry, i| {
        if (entry == null) continue;
        const config = networks.object.values()[i].object.get("ipam").?.object.get("config").?;
        const addresses = config.array.items[0].object.get("aux_addresses") orelse continue;
        if (addresses.object.count() == 0) continue;
        var sorted: Map = .empty;
        for (try @import("config_hash.zig").sortedKeys(a, addresses.object)) |key| {
            try sorted.put(a, key, addresses.object.get(key).?);
        }
        result[i] = .{ .object = sorted };
        found = true;
    }
    return if (found) result else null;
}

pub const Attachment = struct {
    allocations: @import("../network/ipam.zig").Requests = @splat(null),
    allocation: ?ipam.Request = null,
    primary: Str,
    gateway_lane: ?u3 = null,
    layout: Str = "",
    membership: u8 = 1,
    internal: u8 = 0,
    attachable: u8 = 0,
    pub fn requests(self: Attachment) ipam.Requests {
        var result = self.allocations;
        if (self.allocation) |req| result[0] = req;
        return result;
    }

    pub fn hashInto(self: Attachment, hash: *std.crypto.hash.sha2.Sha256, named: bool) void {
        if (named) hash.update(self.primary);
        if (self.attachable != 0) {
            hash.update("\x00attachable\x00");
            hash.update(&.{self.attachable});
        }
        if (self.internal != 0) {
            hash.update("\x00internal\x00");
            hash.update(&.{self.internal});
        }
        for (self.requests(), 0..) |entry, lane| {
            const req = entry orelse continue;
            if (self.layout.len != 0) hash.update(&.{@intCast(lane)});
            hash.update("ipam-v1");
            hash.update(&ipam.bytes(req.pool.network));
            hash.update(&.{req.pool.prefix});
            hash.update(&ipam.bytes(req.pool.gateway));
            hash.update(&ipam.bytes(req.ip));
            if (req.dynamic) |dynamic| {
                hash.update("ip_range");
                hash.update(&ipam.bytes(dynamic.base));
                hash.update(&.{dynamic.prefix});
            }
            if (req.ip == 0) {
                for (req.reserved) |address| hash.update(&ipam.bytes(address));
            }
        }
        if (self.layout.len != 0) {
            hash.update("\x00bridges\x00");
            hash.update(self.layout);
            hash.update(&.{self.membership});
        }
    }

    pub fn validate(self: Attachment, snapshot: wire.Snapshot, named: bool) !void {
        if (self.gateway_lane != null and !snapshot.service_gateway) return error.ServiceGatewayUnavailable;
        if (self.attachable != 0 and !snapshot.attachable_networks) return error.AttachableNetworkUnavailable;
        if (self.internal != 0 and !snapshot.internal_networks) return error.InternalNetworkUnavailable;
        if (named and !snapshot.named_networks) return error.NamedNetworkUnavailable;
        if (ipam.any(self.allocations) and !snapshot.multi_ipam) return error.UnsupportedIPAM;
        for (self.requests()) |entry| {
            const req = entry orelse continue;
            if (!snapshot.ipv4_ipam or (req.dynamic != null and !snapshot.ipv4_ranges)) return error.UnsupportedIPAM;
        }
    }
    pub fn custom(self: Attachment, project: Str) bool {
        return self.layout.len != 0 or self.primary.len != project.len + "_default".len or
            !std.mem.startsWith(u8, self.primary, project) or !std.mem.endsWith(u8, self.primary, "_default");
    }
};

pub fn attachment(arena: Allocator, project: Map, service: Map, multi_bridge: bool) !Attachment {
    const members = service.get("networks") orelse return .{ .primary = "" };
    const networks = project.get("networks").?.object;
    if (networks.count() == 1) {
        const config = networks.values()[0];
        return .{
            .primary = projectName(project),
            .internal = @intFromBool(config.object.contains("internal")),
            .attachable = @intFromBool(config.object.contains("attachable")),
            .allocation = try assignment(arena, project, networks.keys()[0], service, config),
        };
    }
    if (!multi_bridge) return error.MultipleBridgeNetworksUnsupported;
    if (networks.count() > 8) return error.TooManyNetworks;
    if (external(project)) return error.UnsupportedExternalNetwork;
    var names: [8]Str = undefined;
    var bits: u8 = 0;
    var internal: u8 = 0;
    var allocations: ipam.Requests = @splat(null);
    var pools: [8]?ipam.Pool = @splat(null);
    var attachable: u8 = 0;
    for (networks.keys(), networks.values(), 0..) |key, config, i| {
        pools[i] = try pool(config.object.get("ipam").?);
        if (pools[i]) |current| {
            for (pools[0..i]) |prior| if (prior != null and prior.?.overlaps(current)) return error.NetworkOverlap;
            if (members.object.contains(key)) allocations[i] = try assignment(arena, project, key, service, config);
        } else if (try requestedAddress(members.object.get(key) orelse .null) != 0) return error.StaticAddressNeedsSubnet;
        names[i] = config.object.get("name").?.string;
        for (names[0..i]) |prev| if (std.mem.eql(u8, prev, names[i])) return error.DuplicateNetworkName;
        if (!members.object.contains(key)) continue;
        const bit = @as(u8, 1) << @intCast(i);
        bits |= bit;
        if (config.object.contains("internal")) internal |= bit;
        if (config.object.contains("attachable")) attachable |= bit;
    }
    if (bits == 0) return error.UndefinedNetwork;
    return .{ .gateway_lane = preferredGateway(networks, members.object, bits, internal), .allocations = allocations, .primary = names[@ctz(bits)], .membership = bits, .internal = internal, .attachable = attachable, .layout = try std.mem.join(arena, ",", names[0..networks.count()]) };
}

// The guest numbers veth peers by the final project bridge order.
pub fn interfaceNames(a: Allocator, project: Map, service: Map, link: Attachment, supported: bool) ![]const Str {
    const members = service.get("networks") orelse return &.{};
    var names: [8]Str = @splat("");
    var count: usize = 0;
    for (project.get("networks").?.object.keys(), 0..) |key, lane| {
        const item = members.object.get(key) orelse continue;
        if (item == .null) continue;
        const name = try endpointName(item.object) orelse continue;
        if (!supported) return error.InterfaceNamesUnavailable;
        if (lane >= names.len) return error.TooManyNetworks;
        names[lane] = name;
        count = lane + 1;
    }
    if (count == 0) return &.{};
    try @import("../network/interfaces.zig").validate(names[0..count], link.membership, link.allocation != null or ipam.any(link.allocations));
    return a.dupe(Str, names[0..count]);
}

// compose-go v2.17.0 types.ContainerSpec.NetworksByPriority. A service
// MAC follows attachment priority independently of the default route.
pub fn macAddresses(a: Allocator, project: Map, service: Map, supported: bool) ![]const Str {
    const fallback = service.get("mac_address");
    const members = service.get("networks") orelse {
        if (fallback != null) return error.MacAddressRequiresBridge;
        return &.{};
    };
    var values: [8]Str = @splat("");
    var count: usize = 0;
    var preferred: ?usize = null;
    var priority: i64 = std.math.minInt(i64);
    const keys = project.get("networks").?.object.keys();
    for (keys, 0..) |key, lane| {
        const item = members.object.get(key) orelse continue;
        if (lane >= values.len) return error.TooManyNetworks;
        const rank = priorityOf(item, "priority");
        if (preferred == null or rank > priority or (rank == priority and std.mem.lessThan(u8, key, keys[preferred.?]))) {
            preferred = lane;
            priority = rank;
        }
        if (item == .null) continue;
        const mac = item.object.get("mac_address") orelse continue;
        values[lane] = mac.string;
        count = lane + 1;
    }
    if (fallback) |mac| {
        const lane = preferred orelse return error.MacAddressRequiresBridge;
        if (values[lane].len != 0 and !std.ascii.eqlIgnoreCase(values[lane], mac.string)) return error.ConflictingMacAddress;
        values[lane] = mac.string;
        count = @max(count, lane + 1);
    }
    if (count == 0) return &.{};
    if (!supported) return error.MacAddressUnavailable;
    return a.dupe(Str, values[0..count]);
}

pub fn projectName(project: Map) Str {
    const networks = project.get("networks") orelse return "";
    return networks.object.values()[0].object.get("name").?.string;
}

pub const HostMode = enum { config, service, build };

// compose-go v2.17.0 override/merge.go convertIntoSequence compares
// original spellings before types/hostList.go parses separators and IPv6.
// Mapping entries sort by their complete key=value strings. Lists keep
// their order, including when an address still needs interpolation.
pub fn mergeHosts(arena: Allocator, value: Value) !Value {
    if (value == .array) return value;
    if (value != .object) return error.InvalidExtraHost;
    var entries = std.json.Array.init(arena);
    for (value.object.keys(), value.object.values()) |key, item| {
        const addresses: []const Value = if (item == .array) item.array.items else &.{item};
        for (addresses) |address| {
            if (address != .string) return error.InvalidHostAddress;
            if (entries.items.len == hosts.count_max) return error.TooManyExtraHosts;
            const text = try std.fmt.allocPrint(arena, "{s}={s}", .{ key, address.string });
            try entries.append(.{ .string = text });
        }
    }
    std.mem.sort(Value, entries.items, {}, less);
    return .{ .array = entries };
}

// compose-go v2.17.0 types/hostList.go sorts AsList for config.
// Compose v5.8.1 build_bake.go joins each name's addresses in input order.
pub fn normalizeHosts(arena: Allocator, value: Value, host_mode: HostMode) !Value {
    var entries = std.json.Array.init(arena);
    switch (value) {
        .array => |list| for (list.items) |item| {
            if (item != .string) return error.InvalidExtraHost;
            // NewHostsList prefers '=' over ':' and splits only list values.
            const text = item.string;
            const sep = std.mem.findScalar(u8, text, '=') orelse
                std.mem.findScalar(u8, text, ':') orelse return error.InvalidExtraHost;
            var addresses = std.mem.splitScalar(u8, text[sep + 1 ..], ',');
            while (addresses.next()) |address|
                try appendHost(arena, &entries, text[0..sep], address, host_mode);
        },
        .object => |map| for (map.keys(), map.values()) |key, item| {
            const addresses: []const Value = if (item == .array) item.array.items else &.{item};
            for (addresses) |address| {
                if (address != .string) return error.InvalidHostAddress;
                try appendHost(arena, &entries, key, address.string, host_mode);
            }
        },
        else => return error.InvalidExtraHost,
    }
    if (host_mode != .build) std.mem.sort(Value, entries.items, {}, less);
    return .{ .array = entries };
}

fn appendHost(arena: Allocator, entries: *std.json.Array, name: Str, raw: Str, host_mode: HostMode) !void {
    // HostsList.cleanup validates the separators and strips one bracket
    // pair. Keep strict Engine validation before launch and build.
    if (name.len == 0 or std.mem.findAny(u8, name, ":=") != null) return error.InvalidHostName;
    const address = if (raw.len > 2 and raw[0] == '[' and raw[raw.len - 1] == ']')
        raw[1 .. raw.len - 1]
    else
        raw;
    if (host_mode != .config) _ = try hosts.Entry.init(name, raw);
    if (entries.items.len == hosts.count_max) return error.TooManyExtraHosts;
    const text = try std.fmt.allocPrint(arena, "{s}={s}", .{ name, address });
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

// Compose spec 2109aa20 05-services.md networks.gw_priority. The
// transport layout is shared, but each namespace has its own default route.
fn priorityOf(value: Value, field: Str) i64 {
    if (value != .object) return 0;
    return if (value.object.get(field)) |n| n.integer else 0;
}

fn precedes(left: Value, right: Value) bool {
    const gateway = priorityOf(left, "gw_priority");
    const other = priorityOf(right, "gw_priority");
    if (gateway != other) return gateway > other;
    return priorityOf(left, "priority") > priorityOf(right, "priority");
}

// Engine API v1.52 EndpointSettings.GwPriority is a signed int64.
pub fn gatewayPriorities(project: Map, service: Map) ?[8]i64 {
    const members = service.get("networks") orelse return null;
    const networks = project.get("networks").?.object;
    var values: [8]i64 = @splat(0);
    std.debug.assert(networks.count() <= values.len);
    for (networks.keys(), 0..) |key, lane| {
        const member = members.object.get(key) orelse continue;
        values[lane] = priorityOf(member, "gw_priority");
    }
    return if (std.mem.allEqual(i64, &values, 0)) null else values;
}

fn preferredGateway(networks: Map, members: Map, bits: u8, internal: u8) ?u3 {
    const eligible = bits & ~internal;
    if (@popCount(eligible) < 2) return null;
    const first: u3 = @intCast(@ctz(eligible));
    var best = first;
    for (networks.keys(), 0..) |key, index| {
        const lane: u3 = @intCast(index);
        if (eligible & (@as(u8, 1) << lane) == 0) continue;
        if (precedes(members.get(key).?, members.get(networks.keys()[best]).?)) best = lane;
    }
    return if (first == best) null else best;
}

// Keep ordinary bridges before internal ones so the first transport
// lane of a mixed attachment is always eligible for outbound traffic.
pub fn orderBridges(a: Allocator, networks: *Map) !void {
    if (networks.count() < 2 or networks.count() > 8) return;
    var sorted: Map = .empty;
    for ([_]bool{ false, true }) |internal| {
        for (networks.keys(), networks.values()) |key, config| {
            if (config.object.contains("internal") == internal) try sorted.put(a, key, config);
        }
    }
    networks.* = sorted;
}

test "service and hook gateway preferences leave the shared bridge layout intact" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const model = @import("model.zig");
    const yaml =
        \\networks: {back: {enable_ipv4: true, enable_ipv6: false}, front: {}}
        \\services:
        \\  gateway:
        \\    image: alpine
        \\    mac_address: "02:42:ac:11:00:02"
        \\    networks: {back: {priority: 5.75, interface_name: db0}, front: {gw_priority: 1.5, interface_name: eth0, mac_address: "02:42:ac:11:00:03"}}
    ;
    const project = try model.normalize(a, yaml, .{ .fallback = "demo" });
    const service = project.object.get("services").?.object.get("gateway").?.object;
    const endpoints = service.get("networks").?.object;
    try t.expectEqual(5, endpoints.get("back").?.object.get("priority").?.integer);
    try t.expectEqual(1, endpoints.get("front").?.object.get("gw_priority").?.integer);
    const link = try attachment(a, project.object, service, true);
    try t.expectEqualStrings("demo_back", link.primary);
    try t.expectEqualStrings("demo_back,demo_front", link.layout);
    try t.expectEqual(1, link.gateway_lane.?);
    const macs = try macAddresses(a, project.object, service, true);
    try t.expectEqualStrings("02:42:ac:11:00:03", macs[1]);
    try t.expectEqualStrings("02:42:ac:11:00:02", macs[0]);
    try t.expectError(error.MacAddressUnavailable, macAddresses(a, project.object, service, false));
    const names = try interfaceNames(a, project.object, service, link, true);
    try t.expectEqualStrings("eth0", names[1]);
    try t.expectEqualStrings("db0", names[0]);
    try t.expectError(error.InterfaceNamesUnavailable, interfaceNames(a, project.object, service, link, false));
    try t.expectEqual(3, link.membership);
    const mixed = (try model.normalize(a, yaml ++
        \\
        \\  api:
        \\    image: alpine
        \\    networks: {back: {gw_priority: 2}, front: null}
        \\    pre_start: [{command: prepare, networks: {front: {gw_priority: 3}}}]
    , .{ .fallback = "demo" })).object;
    const api = mixed.get("services").?.object.get("api").?.object;
    const hook = api.get("pre_start").?.array.items[0].object;
    const api_link = try attachment(a, mixed, api, true);
    try t.expectEqualStrings(link.layout, api_link.layout);
    try t.expectEqual(null, api_link.gateway_lane);
    try t.expectEqual(1, (try attachment(a, mixed, hook, true)).gateway_lane.?);
    for ([_]Str{ "enable_ipv6: true", "enable_ipv4: false", "internal: true, external: true", "attachable: true, external: true" }) |field| {
        const input = try std.fmt.allocPrint(a, "services: {{web: {{image: x}}}}\nnetworks: {{default: {{{s}}}}}", .{field});
        try t.expectError(error.UnsupportedNetworkField, model.normalize(a, input, .{ .fallback = "demo" }));
    }
}

test "Compose dynamic leases skip auxiliary and static reservations" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const model = @import("model.zig");
    const yaml =
        \\networks:
        \\  default:
        \\    ipam:
        \\      x-owner: test
        \\      config:
        \\        - subnet: 172.28.0.0/24
        \\          x-zone: local
        \\          ip_range: 172.28.0.64/26
        \\          aux_addresses: {router: 172.28.0.64}
        \\services:
        \\  web: {image: alpine}
        \\  db: {image: alpine, networks: {default: {ipv4_address: 172.28.0.65}}}
    ;
    const project = try model.normalize(a, yaml, .{ .fallback = "demo" });
    const services = project.object.get("services").?.object;
    const link = try attachment(a, project.object, services.get("web").?.object, false);
    const req = link.allocation.?;
    try t.expectEqual(try ipam.parse("172.28.0.66"), try req.pool.nextIn(req.dynamic, req.reserved));
    const init = try model.normalize(a, yaml ++
        \\
        \\  worker:
        \\    image: alpine
        \\    pre_start:
        \\      - {command: first, networks: {default: {ipv4_address: 172.28.0.66}}}
        \\      - {command: second, networks: {default: {ipv4_address: 172.28.0.66}}}
    , .{ .fallback = "demo" });
    const web = init.object.get("services").?.object.get("web").?.object;
    const lease = (try attachment(a, init.object, web, false)).allocation.?;
    try t.expectEqual(3, lease.reserved.len);
    try t.expectEqual(try ipam.parse("172.28.0.67"), try lease.pool.nextIn(lease.dynamic, lease.reserved));
    const duplicate = try model.normalize(a, yaml ++ "\n  other: {image: alpine, networks: {default: {ipv4_address: 172.28.0.64}}}", .{ .fallback = "demo" });
    const other = duplicate.object.get("services").?.object.get("other").?.object;
    try t.expectError(error.DuplicateIPAddress, attachment(a, duplicate.object, other, false));
}

test "bridge defaults follow the selected gateway and endpoint names are validated" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = @import("model.zig");
    const yaml =
        \\networks:
        \\  internal: {}
        \\  public:
        \\    driver_opts: {com.docker.network.bridge.host_binding_ipv4: 127.0.0.1}
        \\services:
        \\  web:
        \\    image: alpine
        \\    networks:
        \\      internal: {}
        \\      public:
        \\        gw_priority: 1
        \\        driver_opts: {com.docker.network.endpoint.ifname: web0}
        \\  db: {image: alpine, networks: [internal]}
    ;
    const project = (try model.normalize(a, yaml, .{ .fallback = "demo" })).object;
    const services = project.get("services").?.object;
    const web = services.get("web").?.object;
    const link = try attachment(a, project, web, true);
    try t.expectEqualStrings("127.0.0.1", try bindingAddress(project, link));
    const names = try interfaceNames(a, project, web, link, true);
    try t.expectEqualStrings("web0", names[1]);
    const db = try attachment(a, project, services.get("db").?.object, true);
    try t.expectEqualStrings("", try bindingAddress(project, db));
    const prefix = "services: {app: {image: alpine}}\nnetworks: {default: {";
    try t.expectError(error.UnsupportedNetworkDriver, model.normalize(a, prefix ++ "driver: macvlan}}", .{ .fallback = "demo" }));
    try t.expectError(error.UnsupportedIPAM, model.normalize(a, prefix ++ "ipam: {driver: custom}}}", .{ .fallback = "demo" }));
    try t.expectError(error.UnsupportedIPAM, model.normalize(a, prefix ++ "ipam: {config: [{subnet: 172.24.0.0/24}, {subnet: 172.25.0.0/24}]}}}", .{ .fallback = "demo" }));
    const base = prefix ++ "driver_opts: {";
    try t.expectError(error.UnsupportedIP, model.normalize(a, base ++ binding_key ++ ": 192.0.2.1}}}", .{ .fallback = "demo" }));
    try t.expectError(error.UnsupportedNetworkDriverOption, model.normalize(a, base ++ "other: value}}}", .{ .fallback = "demo" }));
    const endpoint = "services: {app: {image: alpine, networks: {default: {interface_name: web0, driver_opts: {" ++ interface_key;
    try t.expectError(error.ConflictingInterfaceName, model.normalize(a, endpoint ++ ": eth0}}}}}", .{ .fallback = "demo" }));
    try t.expectError(error.InvalidInterfaceName, model.normalize(a, endpoint ++ ": lo}}}}}", .{ .fallback = "demo" }));
}

test "Compose multi-bridge allocation requires advertised support and disjoint pools" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const model = @import("model.zig");
    const yaml =
        \\services:
        \\  web: {image: alpine, networks: [front, back]}
        \\networks:
        \\  front: {ipam: {config: [{subnet: 172.28.0.0/24}]}}
        \\  back: {ipam: {config: [{subnet:
    ;
    for ([_]Str{ "172.29.0.0/24", "172.28.0.128/25" }, 0..) |cidr, index| {
        const input = try std.mem.concat(a, u8, &.{ yaml, " ", cidr, "}]}}" });
        const project = try model.normalize(a, input, .{ .fallback = "demo" });
        const service = project.object.get("services").?.object.get("web").?.object;
        const result = attachment(a, project.object, service, true);
        if (index == 1) {
            try t.expectError(error.NetworkOverlap, result);
            continue;
        }
        const link = try result;
        try t.expect(link.allocations[0] != null and link.allocations[1] != null);
        var snapshot: wire.Snapshot = .{ .containers = &.{}, .images = &.{}, .volumes = false, .publish = false, .export_path = null, .writable = false, .named_networks = true, .ipv4_ipam = true, .multi_bridge = true };
        try t.expectError(error.UnsupportedIPAM, link.validate(snapshot, true));
        snapshot.multi_ipam = true;
        try link.validate(snapshot, true);
    }
}

test "extra_hosts expands list addresses within the launch budget" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var list = std.json.Array.init(arena);
    try list.append(.{ .string = "mirror=192.0.2.1,invalid" });
    try std.testing.expectError(error.InvalidHostAddress, normalizeHosts(arena, .{ .array = list }, .service));
    try std.testing.expectError(error.InvalidHostAddress, normalizeHosts(arena, .{ .array = list }, .build));
    list.items[0].string = "bad:name=192.0.2.1";
    try std.testing.expectError(error.InvalidHostName, normalizeHosts(arena, .{ .array = list }, .config));
    var oversized: std.ArrayList(u8) = .empty;
    try oversized.appendSlice(arena, "mirror=192.0.2.1");
    for (0..hosts.count_max) |_| try oversized.appendSlice(arena, ",192.0.2.2");
    list.items[0].string = oversized.items;
    try std.testing.expectError(error.TooManyExtraHosts, normalizeHosts(arena, .{ .array = list }, .service));
}
