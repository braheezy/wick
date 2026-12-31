// Compose spec 2109aa20, 05-services.md networks and 06-networks.md ipam.
const std = @import("std");
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const ipam = @import("../network/ipam.zig");
const Local = @import("../network/LinkLocal.zig");
const eq = std.mem.eql;

fn ipv6(value: Value, prefix: bool) !void {
    if (value != .string) return error.InvalidIPv6Address;
    var parts = std.mem.splitScalar(u8, value.string, '/');
    _ = std.Io.net.IpAddress.parseIp6(parts.next().?, 0) catch return error.InvalidIPv6Address;
    if (prefix) {
        const bits = std.fmt.parseInt(u8, parts.next() orelse return error.InvalidSubnet, 10) catch return error.InvalidSubnet;
        if (bits > 128) return error.InvalidSubnet;
    }
    if (parts.next() != null) return error.InvalidIPv6Address;
}

fn ipv6Row(row: Map) !void {
    for (row.keys(), row.values()) |key, v| {
        if (eq(u8, key, "subnet") or eq(u8, key, "ip_range")) {
            try ipv6(v, true);
        } else if (eq(u8, key, "gateway")) {
            try ipv6(v, false);
        } else if (eq(u8, key, "aux_addresses")) {
            if (v != .object) return error.InvalidIPv6Address;
            for (v.object.values()) |addr| try ipv6(addr, false);
        } else return error.UnsupportedIPAM;
    }
}

fn rows(value: Value) !void {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > 2) return error.UnsupportedIPAM;
    var v4 = false;
    var v6 = false;
    for (value.array.items) |row| {
        if (row != .object) return error.InvalidSubnet;
        const subnet = row.object.get("subnet") orelse return error.InvalidSubnet;
        if (subnet != .string) return error.InvalidSubnet;
        if (std.mem.findScalar(u8, subnet.string, ':') != null) {
            if (v6) return error.UnsupportedIPAM;
            try ipv6Row(row.object);
            v6 = true;
        } else {
            if (v4) return error.UnsupportedIPAM;
            _ = try ipam.config(row, true);
            v4 = true;
        }
    }
}

pub fn options(value: Value) !bool {
    if (value != .object) return error.UnsupportedNetworkDriverOption;
    for (value.object.values()) |v| if (v != .string) return error.UnsupportedNetworkDriverOption;
    return value.object.count() != 0;
}

// compose-go v2.17.0 types.IPAMConfig leaves address interpretation to the driver.
fn renderPool(row: *Value) !void {
    if (row.* != .object) return error.InvalidSubnet;
    var i = row.object.count();
    while (i > 0) {
        i -= 1;
        const key = row.object.keys()[i];
        const v = row.object.values()[i];
        if (eq(u8, key, "aux_addresses")) {
            if (try options(v)) continue;
        } else if (eq(u8, key, "subnet") or eq(u8, key, "ip_range") or eq(u8, key, "gateway")) {
            if (v != .string) return error.InvalidSubnet;
            if (v.string.len != 0) continue;
        } else if (!std.mem.startsWith(u8, key, "x-")) return error.UnsupportedIPAM;
        _ = row.object.orderedRemove(key);
    }
}

// Compose spec 2109aa20, 11-extension.md. Extension entries are
// metadata, never driver settings or pool allocation requests.
const stripExtensions = @import("resource_metadata.zig").removeExtensions;

pub fn normalize(input: Value, launch: bool) !Value {
    if (input != .object) return error.UnsupportedIPAM;
    var result = input;
    stripExtensions(&result.object);
    for (result.object.keys(), result.object.values()) |key, v| {
        if (eq(u8, key, "config")) {
            if (v != .array) return error.UnsupportedIPAM;
            for (v.array.items) |*row| {
                if (row.* != .object) return error.InvalidSubnet;
                stripExtensions(&row.object);
                if (!launch) try renderPool(row);
            }
            if (launch) try rows(v);
        } else if (eq(u8, key, "options")) {
            if (v != .object) return error.InvalidIPAMOptions;
            for (v.object.values()) |option| if (option != .string) return error.InvalidIPAMOptions;
        } else if (!eq(u8, key, "driver") or v != .string or (launch and !eq(u8, v.string, "default"))) return error.UnsupportedIPAM;
    }
    if (result.object.get("driver")) |v| {
        if (v.string.len == 0) _ = result.object.orderedRemove("driver");
    }
    if (result.object.get("config")) |v| {
        if (v.array.items.len == 0) _ = result.object.orderedRemove("config");
    }
    if (result.object.get("options")) |opts| {
        if (opts.object.count() == 0) _ = result.object.orderedRemove("options");
    }
    return result;
}

pub fn membership(item: *Map) !void {
    if (item.get("ipv6_address")) |v| try ipv6(v, false);
    const addresses = item.get("link_local_ips") orelse return;
    if (addresses != .array) return error.InvalidLinkLocalAddress;
    for (addresses.array.items) |value| {
        if (value != .string) return error.InvalidLinkLocalAddress;
        _ = std.Io.net.IpAddress.parse(value.string, 0) catch return error.InvalidLinkLocalAddress;
    }
    if (addresses.array.items.len == 0) _ = item.orderedRemove("link_local_ips");
}

pub fn local(project: Map, service: Map, link: @import("network.zig").Attachment, interfaces: []const Str, supported: bool) !?Local {
    const members = service.get("networks") orelse return null;
    var selected: ?Local = null;
    for (project.get("networks").?.object.keys(), 0..) |key, lane| {
        const item = members.object.get(key) orelse continue;
        if (item == .null) continue;
        const list = item.object.get("link_local_ips") orelse continue;
        if (!supported) return error.LinkLocalUnavailable;
        if (selected != null or lane >= 8) return error.InvalidLinkLocalLane;
        var result: Local = .{ .lane = @intCast(lane) };
        if (list.array.items.len > result.ips.len) return error.TooManyLinkLocalAddresses;
        for (list.array.items, 0..) |v, i| result.ips[i] = try ipam.parse(v.string);
        try result.validateNetworks(link.membership, interfaces, link.requests());
        selected = result;
    }
    return selected;
}
