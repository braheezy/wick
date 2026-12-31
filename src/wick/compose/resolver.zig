// compose-go v2.17.0 types.ServiceConfig, DNSOpts and DNSSearch.
const std = @import("std");
const dns = @import("../network/resolv.zig");
const hosts = @import("../network/extra_hosts.zig");
const Str = []const u8;
const Map = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

pub fn normalize(arena: Allocator, service: *Map, diagnostic: *@import("model.zig").Diagnostic, launch: bool) !void {
    if (service.get("hostname")) |name| {
        diagnostic.field = "hostname";
        if (name != .string) return error.ExpectedString;
        if (name.string.len == 0) {
            _ = service.orderedRemove("hostname");
        } else if (launch) try hosts.validateHostname(name.string);
    }
    if (!service.contains("dns") and !service.contains("domainname") and !service.contains("dns_opt") and !service.contains("dns_search")) return;
    if (service.get("domainname")) |domain| {
        diagnostic.field = "domainname";
        if (domain != .string) return error.InvalidHostName;
        if (domain.string.len == 0) {
            _ = service.orderedRemove("domainname");
        } else if (launch) {
            const name = if (service.get("hostname")) |v| v.string else "0123456789ab";
            var buffer: [64]u8 = @splat(0);
            _ = try hosts.qualified(name, domain.string, &buffer);
        }
    }
    for ([_]Str{ "dns", "dns_opt", "dns_search" }) |key| {
        const value = service.getPtr(key) orelse continue;
        diagnostic.field = key;
        try normalizeList(arena, value, key);
        if (value.array.items.len == 0) _ = service.orderedRemove(key);
    }
    if (!launch) return;
    var file: dns.File = @splat(0);
    const resolver = try config(arena, service.*);
    _ = resolver.render(true, true, &file) catch |err| {
        diagnostic.field = switch (err) {
            error.InvalidHostName => "dns_search",
            error.InvalidDnsServer, error.TooManyDnsServers => "dns",
            else => "dns_opt",
        };
        return err;
    };
}

// Compose 5.8.1 drops duplicate resolver entries after merging layers.
fn normalizeList(arena: Allocator, value: *std.json.Value, key: Str) !void {
    if (value.* == .string and !std.mem.eql(u8, key, "dns_opt")) {
        var items = std.json.Array.init(arena);
        try items.append(value.*);
        value.* = .{ .array = items };
    }
    if (value.* != .array) return error.InvalidDnsList;
    for (value.array.items) |item| if (item != .string) return error.InvalidDnsList;
    try @import("merge.zig").uniqueList(arena, &value.array, key);
}

fn entries(arena: Allocator, service: Map, key: Str) ![]const Str {
    const value = service.get(key) orelse return &.{};
    const raw = value.array.items;
    if (raw.len > dns.max_items) return error.TooManyDnsEntries;
    const items = try arena.alloc(Str, raw.len);
    for (raw, items) |item, *out| {
        if (item != .string) return error.InvalidDnsList;
        out.* = item.string;
    }
    return items;
}

fn config(arena: Allocator, service: Map) !dns.Config {
    return .{ .servers = try entries(arena, service, "dns"), .options = try entries(arena, service, "dns_opt"), .search = try entries(arena, service, "dns_search") };
}

pub fn plan(arena: Allocator, service: Map, available: bool, mounts: []const @import("../container/mount.zig").Mount) !dns.Config {
    const resolver = try config(arena, service);
    const domain = service.contains("domainname");
    if (!available and (domain or resolver.enabled())) return error.ResolverUnavailable;
    for (mounts) |mount| {
        if (resolver.conflicts(mount.Target)) return error.ConflictingMounts;
        if (domain and hosts.conflicts(mount.Target)) return error.ExtraHostsMountConflict;
    }
    return resolver;
}
