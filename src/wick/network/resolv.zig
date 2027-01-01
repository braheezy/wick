// Compose spec 2109aa20 05-services.md dns_opt, dns_search and domainname.
// Engine v1.52 HostConfig.DnsOptions and DnsSearch. Keep the Wick nameserver
// and reject tokens that could inject additional resolv.conf directives.
const std = @import("std");
const hosts = @import("extra_hosts.zig");
const Str = []const u8;
pub const max_items = 32;
const docker_dns = @import("dns_config.zig");
pub const File = [docker_dns.file_bytes_max]u8;

pub const Config = struct {
    docker: bool = false,
    servers: []const Str = &.{},
    search: []const Str = &.{},
    options: []const Str = &.{},

    pub fn enabled(self: Config) bool {
        return self.servers.len != 0 or self.search.len != 0 or self.options.len != 0;
    }

    pub fn render(self: Config, private: bool, connected: bool, buffer: *File) !Str {
        if (self.docker and self.enabled()) {
            const mode: docker_dns.Mode = if (private) .private else if (connected) .default else .isolated;
            return docker_dns.render(.{
                .nameservers = self.servers,
                .search = self.search,
                .options = self.options,
            }, mode, buffer);
        }
        if (self.search.len > max_items or self.options.len > max_items) return error.TooManyDnsEntries;
        var writer = std.Io.Writer.fixed(buffer[0..1536]);
        if (self.servers.len > 3) return error.TooManyDnsServers;
        if (self.servers.len != 0) {
            for (self.servers) |server| {
                if (server.len > 15 or std.mem.indexOfNone(u8, server, "0123456789.") != null)
                    return error.InvalidDnsServer;
                _ = std.Io.net.IpAddress.parse(server, 0) catch return error.InvalidDnsServer;
                if (!private) try writer.print("nameserver {s}\n", .{server});
            }
        }
        if (private) {
            try writer.writeAll("nameserver 10.74.0.1\n");
        } else if (connected and self.servers.len == 0) try writer.writeAll("nameserver 10.73.0.3\n");
        if (self.search.len != 0) {
            try writer.writeAll("search");
            for (self.search) |suffix| {
                if (!std.mem.eql(u8, suffix, ".")) {
                    const name = if (std.mem.endsWith(u8, suffix, ".")) suffix[0 .. suffix.len - 1] else suffix;
                    try hosts.validateDomain(name);
                }
                try writer.print(" {s}", .{suffix});
            }
            try writer.writeByte('\n');
        }
        if (self.options.len != 0) {
            try writer.writeAll("options");
            for (self.options) |option| {
                if (option.len == 0 or option.len > 64) return error.InvalidDnsOption;
                for (option) |ch| {
                    if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != ':' and ch != '_')
                        return error.InvalidDnsOption;
                }
                try writer.print(" {s}", .{option});
            }
            try writer.writeByte('\n');
        } else if (private and self.servers.len == 0) try writer.writeAll("options attempts:2 timeout:3\n");
        return writer.buffered();
    }

    pub fn conflicts(self: Config, target: Str) bool {
        return self.enabled() and (std.mem.eql(u8, target, "/etc") or std.mem.eql(u8, target, "/etc/resolv.conf") or
            std.mem.startsWith(u8, target, "/etc/resolv.conf/"));
    }
};

// The create request is temporary. Retain the validated, space-free tokens
// for inspect without keeping pointers into the request arena.
pub const Stored = struct {
    bytes: Str = "",

    pub fn save(self: *Stored, items: []const Str) !void {
        if (items.len != 0) self.bytes = try std.mem.join(std.heap.smp_allocator, " ", items);
    }

    pub fn clear(self: *Stored) void {
        if (self.bytes.len != 0) std.heap.smp_allocator.free(self.bytes);
        self.* = .{};
    }

    pub fn jsonStringify(self: Stored, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        var iter = std.mem.tokenizeScalar(u8, self.bytes, ' ');
        while (iter.next()) |item| try writer.write(item);
        try writer.endArray();
    }
};

test "resolver preserves managed nameserver and rejects directive injection" {
    const t = std.testing;
    var buffer: File = @splat(0);
    var config = Config{ .search = &.{ "svc.example", "." }, .options = &.{ "ndots:2", "rotate" } };
    try t.expectEqualStrings("nameserver 10.74.0.1\nsearch svc.example .\noptions ndots:2 rotate\n", try config.render(true, false, &buffer));
    try t.expect(config.conflicts("/etc/resolv.conf"));
    config.servers = &.{"127.0.0.1"};
    try t.expectEqualStrings("nameserver 127.0.0.1\nsearch svc.example .\noptions ndots:2 rotate\n", try config.render(false, true, &buffer));
    try t.expectEqualStrings("nameserver 10.74.0.1\nsearch svc.example .\noptions ndots:2 rotate\n", try config.render(true, true, &buffer));
    config.servers = &.{"127.0.0.1\n"};
    try t.expectError(error.InvalidDnsServer, config.render(false, false, &buffer));
    config.servers = &.{};
    config.search = &.{"foo\nnameserver"};
    try t.expectError(error.InvalidHostName, config.render(false, true, &buffer));
    config.search = &.{};
    config.options = &.{"rotate timeout:1"};
    try t.expectError(error.InvalidDnsOption, config.render(false, false, &buffer));
    config.options = &.{};
    try t.expectEqualStrings("nameserver 10.73.0.3\n", try config.render(false, true, &buffer));
}
