// Docker Engine v1.52 HostConfig.ExtraHosts. Wick launch v2 forwards the
// same entries. Validate on both sides before writing hosts(5) records.
const std = @import("std");
const Str = []const u8;

pub const count_max = 64;
pub const bytes_max = 4096;
const gateway_token = "host-gateway";

pub const Entry = struct {
    name: Str,
    address: Str,

    pub fn parse(text: Str) !Entry {
        const sep = std.mem.findAny(u8, text, "=:") orelse return error.InvalidExtraHost;
        return init(text[0..sep], text[sep + 1 ..]);
    }

    pub fn init(name: Str, raw: Str) !Entry {
        if (name.len == 0 or name.len > 253) return error.InvalidHostName;
        var labels = std.mem.splitScalar(u8, name, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63) return error.InvalidHostName;
            for (label) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_')
                    return error.InvalidHostName;
            }
        }
        const address = if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']')
            raw[1 .. raw.len - 1]
        else
            raw;
        if (!std.mem.eql(u8, address, gateway_token)) {
            if (address.len > 45) return error.InvalidHostAddress;
            for (address) |ch| {
                if (!std.ascii.isHex(ch) and ch != '.' and ch != ':') return error.InvalidHostAddress;
            }
            _ = std.Io.net.IpAddress.parse(address, 0) catch return error.InvalidHostAddress;
        }
        return .{ .name = name, .address = address };
    }
};

// Linux 6.12.121 include/uapi/linux/utsname.h __NEW_UTS_LEN.
pub fn validateHostname(name: Str) !void {
    if (name.len == 0 or name.len > 64) return error.InvalidHostName;
    try validateDomain(name);
}

pub fn validateDomain(name: Str) !void {
    if (name.len == 0 or name.len > 253) return error.InvalidHostName;
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 63 or part[0] == '-' or part[part.len - 1] == '-')
            return error.InvalidHostName;
        for (part) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-') return error.InvalidHostName;
        }
    }
}

// Keep the existing ExtraHosts budget independent of the container record.
pub const File = [bytes_max + 160]u8;

pub fn qualified(name: Str, domain: Str, buffer: *[64]u8) !Str {
    try validateHostname(name);
    if (domain.len == 0) return name;
    try validateDomain(domain);
    return std.fmt.bufPrint(buffer, "{s}.{s}", .{ name, domain }) catch error.InvalidHostName;
}

pub fn renderFile(entries: []const Str, private: bool, name: Str, domain: Str, ip: [4]u8, gateway: ?[4]u8, buffer: *File) !Str {
    const base = try renderInto(entries, private, gateway, buffer[0..bytes_max]);
    if (name.len == 0) return base;
    var storage: [64]u8 = @splat(0);
    const full = try qualified(name, domain, &storage);
    const line = try std.fmt.bufPrint(buffer[base.len..], "{d}.{d}.{d}.{d}\t{s}{s}{s}\n", .{
        ip[0], ip[1], ip[2], ip[3], full, if (domain.len == 0) "" else " ", if (domain.len == 0) "" else name,
    });
    return buffer[0 .. base.len + line.len];
}

pub fn render(entries: []const Str, private: bool, buffer: *[bytes_max]u8) !Str {
    return renderInto(entries, private, null, buffer) catch |err| switch (err) {
        error.WriteFailed => error.ExtraHostsTooLarge,
        else => return err,
    };
}

pub fn conflicts(target: Str) bool {
    return std.mem.eql(u8, target, "/etc") or std.mem.eql(u8, target, "/etc/hosts") or
        std.mem.startsWith(u8, target, "/etc/hosts/");
}

fn renderInto(entries: []const Str, private: bool, gateway: ?[4]u8, buffer: *[bytes_max]u8) !Str {
    if (entries.len > count_max) return error.TooManyExtraHosts;
    var writer = std.Io.Writer.fixed(buffer);
    try writer.writeAll("127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost\n");
    for (entries) |text| {
        const entry = try Entry.parse(text);
        if (std.mem.eql(u8, entry.address, gateway_token)) {
            if (!private) return error.NoHostGateway;
            const ip = gateway orelse @import("discovery.zig").gateway;
            try writer.print("{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] });
        } else try writer.writeAll(entry.address);
        try writer.print("\t{s}\n", .{entry.name});
    }
    return writer.buffered();
}

// A slot owns one compact allocation until removal. Retain the requested
// token for inspect even when the guest resolves it to the bridge address.
pub const Stored = struct {
    bytes: Str = "",

    pub fn init(entries: []const Str, private: bool) !Stored {
        if (entries.len == 0) return .{};
        var scratch: [bytes_max]u8 = undefined;
        _ = try render(entries, private, &scratch);
        const bytes = try std.mem.join(std.heap.smp_allocator, "\x00", entries);
        return .{ .bytes = bytes };
    }

    pub fn clear(self: *Stored) void {
        if (self.bytes.len != 0) std.heap.smp_allocator.free(self.bytes);
        self.* = .{};
    }

    pub fn jsonStringify(self: Stored, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        var entries = std.mem.tokenizeScalar(u8, self.bytes, 0);
        while (entries.next()) |entry| try writer.write(entry);
        try writer.endArray();
    }
};

test "hosts file rejects record injection, oversize input and unavailable gateways" {
    var buffer: [bytes_max]u8 = undefined;
    try std.testing.expectError(error.InvalidHostName, Entry.parse("a\nb:127.0.0.1"));
    try std.testing.expectError(error.InvalidHostAddress, Entry.parse("a=::1\n#"));
    try std.testing.expectError(error.InvalidHostAddress, Entry.parse("a:192.0.2.256"));
    try std.testing.expectError(error.NoHostGateway, render(&.{"a:host-gateway"}, false, &buffer));
    const many: [count_max + 1]Str = @splat("a:127.0.0.1");
    try std.testing.expectError(error.TooManyExtraHosts, render(&many, true, &buffer));
    const large: [count_max]Str = @splat("example.example.example.example.example.example.example.example:192.0.2.1");
    try std.testing.expectError(error.ExtraHostsTooLarge, render(&large, true, &buffer));
    const data = try render(&.{ "a:host-gateway", "b=[::1]" }, true, &buffer);
    try std.testing.expect(std.mem.endsWith(u8, data, "10.74.0.1\ta\n::1\tb\n"));
}

test "container hosts record uses the local slot address and preserves extra hosts" {
    const t = std.testing;
    var buffer: File = @splat(0);
    const ip = [4]u8{ 10, 74, 0, 2 };
    const data = try renderFile(&.{"gateway:host-gateway"}, true, "web", "test", ip, null, &buffer);
    try t.expect(std.mem.endsWith(u8, data, "10.74.0.1\tgateway\n10.74.0.2\tweb.test web\n"));
    for ([_]Str{ "a..b", "a.", "-x", "x-", "a b", "a\nb", "bad\x00name", &@as([65]u8, @splat('a')) }) |name| {
        try t.expectError(error.InvalidHostName, renderFile(&.{}, true, name, "", ip, null, &buffer));
    }
}
