// Engine API v1.52 HostConfig.Dns, DnsSearch and DnsOptions. Moby v28.5.1
// daemon/container_operations.go and libnetwork/internal/resolvconf.
// Resolver text is generated in the container namespace, never on the Mac.
const std = @import("std");
const Str = []const u8;

pub const nameservers_max = 3;
pub const search_max = 6;
pub const search_bytes_max = 256;
pub const options_max = 16;
pub const option_bytes_max = 64;
pub const file_bytes_max = 2048;

comptime {
    std.debug.assert(nameservers_max * ("nameserver ".len + 15 + 1) +
        "search ".len + search_bytes_max + 1 +
        "options ".len + options_max * (option_bytes_max + 1) + 32 <= file_bytes_max);
}

pub const Mode = enum { isolated, default, private };

pub const Config = struct {
    nameservers: []const Str = &.{},
    search: []const Str = &.{},
    options: []const Str = &.{},

    pub fn configured(self: Config) bool {
        return self.nameservers.len != 0 or self.search.len != 0 or self.options.len != 0;
    }

    pub fn validate(self: Config) !void {
        if (self.nameservers.len > nameservers_max or self.search.len > search_max or
            self.options.len > options_max) return error.TooManyDNSSettings;
        for (self.nameservers) |value| try validateNameserver(value);
        var search_bytes: usize = 0;
        for (self.search) |value| {
            try validateSearch(value);
            search_bytes += value.len + 1;
        }
        if (search_bytes > search_bytes_max) return error.DNSSearchTooLarge;
        for (self.options) |value| try validateOption(value);
    }

    pub fn validateNetwork(self: Config, private: bool, image_run: bool) !void {
        try self.validate();
        if (!image_run and self.configured()) return error.UnsupportedFixture;
        // A private bridge needs its scoped resolver. Sending configured
        // upstream traffic from PID 1 could bypass the namespace's routes.
        if (private and self.nameservers.len != 0) return error.UnsupportedPrivateDNS;
    }
};

pub fn validateNameserver(value: Str) !void {
    _ = @import("ipam.zig").parse(value) catch return error.InvalidDNSServer;
}

pub fn validateSearch(value: Str) !void {
    if (std.mem.eql(u8, value, ".")) return;
    const domain = if (std.mem.endsWith(u8, value, ".")) value[0 .. value.len - 1] else value;
    if (domain.len == 0 or domain.len > 253) return error.InvalidDNSSearch;
    var labels = std.mem.splitScalar(u8, domain, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidDNSSearch;
        if (label[0] == '-' or label[label.len - 1] == '-') return error.InvalidDNSSearch;
        for (label) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-') return error.InvalidDNSSearch;
        }
    }
}

pub fn validateOption(value: Str) !void {
    if (value.len == 0 or value.len > option_bytes_max) return error.InvalidDNSOption;
    const name = std.mem.sliceTo(value, ':');
    if (name.len == 0) return error.InvalidDNSOption;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_')
            return error.InvalidDNSOption;
    }
    if (name.len == value.len) return;
    const argument = value[name.len + 1 ..];
    if (argument.len == 0) return error.InvalidDNSOption;
    for (argument) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.')
            return error.InvalidDNSOption;
    }
}

pub fn conflicts(target: Str) bool {
    return std.mem.eql(u8, target, "/etc") or std.mem.eql(u8, target, "/etc/resolv.conf") or
        std.mem.startsWith(u8, target, "/etc/resolv.conf/");
}

pub fn render(config: Config, mode: Mode, buffer: *[file_bytes_max]u8) !Str {
    try config.validateNetwork(mode == .private, true);
    var writer = std.Io.Writer.fixed(buffer);
    if (config.nameservers.len == 0) {
        switch (mode) {
            .isolated => {},
            .default => try writer.writeAll("nameserver 10.73.0.3\n"),
            .private => try writer.writeAll("nameserver 10.74.0.1\n"),
        }
    } else {
        for (config.nameservers) |value| try writer.print("nameserver {s}\n", .{value});
    }
    try writeSearch(&writer, config.search);
    try writeOptions(&writer, config, mode);
    return writer.buffered();
}

fn writeSearch(writer: *std.Io.Writer, search: []const Str) !void {
    var written = false;
    for (search) |domain| {
        if (std.mem.eql(u8, domain, ".")) continue;
        try writer.print("{s}{s}", .{ if (written) " " else "search ", domain });
        written = true;
    }
    if (written) try writer.writeByte('\n');
}

fn writeOptions(writer: *std.Io.Writer, config: Config, mode: Mode) !void {
    if (mode != .private and config.options.len == 0) return;
    try writer.writeAll("options");
    var has_ndots = false;
    for (config.options) |option| {
        if (std.mem.eql(u8, std.mem.sliceTo(option, ':'), "ndots")) has_ndots = true;
        try writer.print(" {s}", .{option});
    }
    if (mode == .private) {
        if (config.options.len == 0) try writer.writeAll(" attempts:2 timeout:3");
        if (config.configured() and !has_ndots) try writer.writeAll(" ndots:0");
    }
    try writer.writeByte('\n');
}

// The lifecycle record owns compact NUL-delimited lists. Requested
// values are inspected independently of the generated resolver defaults.
const List = struct {
    bytes: Str = "",

    fn init(entries: []const Str) !List {
        if (entries.len == 0) return .{};
        return .{ .bytes = try std.mem.join(std.heap.smp_allocator, "\x00", entries) };
    }

    fn clear(self: *List) void {
        if (self.bytes.len != 0) std.heap.smp_allocator.free(self.bytes);
        self.* = .{};
    }

    pub fn jsonStringify(self: List, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        var entries = std.mem.tokenizeScalar(u8, self.bytes, 0);
        while (entries.next()) |entry| try writer.write(entry);
        try writer.endArray();
    }
};

pub const Stored = struct {
    nameservers: List = .{},
    search: List = .{},
    options: List = .{},

    pub fn init(config: Config) !Stored {
        try config.validate();
        var stored = Stored{};
        errdefer stored.clear();
        stored.nameservers = try List.init(config.nameservers);
        stored.search = try List.init(config.search);
        stored.options = try List.init(config.options);
        return stored;
    }

    pub fn clear(self: *Stored) void {
        self.nameservers.clear();
        self.search.clear();
        self.options.clear();
    }
};

test "resolver rendering preserves defaults and scoped DNS" {
    const t = std.testing;
    var buffer: [file_bytes_max]u8 = undefined;
    try t.expectEqualStrings("nameserver 10.73.0.3\n", try render(.{}, .default, &buffer));
    try t.expectEqualStrings(
        "nameserver 10.74.0.1\noptions attempts:2 timeout:3\n",
        try render(.{}, .private, &buffer),
    );
    const config = Config{
        .nameservers = &.{ "127.0.0.1", "192.0.2.1" },
        .search = &.{ "lab.test", "." },
        .options = &.{ "ndots:1", "timeout:2" },
    };
    try t.expectEqualStrings(
        "nameserver 127.0.0.1\nnameserver 192.0.2.1\nsearch lab.test\noptions ndots:1 timeout:2\n",
        try render(config, .default, &buffer),
    );
    try t.expectError(error.UnsupportedPrivateDNS, render(config, .private, &buffer));
    try t.expectEqualStrings(
        "nameserver 10.74.0.1\nsearch lab.test\noptions attempts:2 timeout:3 ndots:0\n",
        try render(.{ .search = &.{"lab.test"} }, .private, &buffer),
    );
    try t.expectEqualStrings("", try render(.{ .search = &.{"."} }, .isolated, &buffer));
}

test "DNS settings reject injected records and bound the resolver file" {
    const t = std.testing;
    for ([_]Str{ "0.0.0.0", "::1", "1.2.3.4\nnameserver 8.8.8.8" }) |bad|
        try t.expectError(error.InvalidDNSServer, validateNameserver(bad));
    for ([_]Str{ "lab..test", "lab.test\noptions rotate", "lab.test #", "-lab.test" }) |bad|
        try t.expectError(error.InvalidDNSSearch, validateSearch(bad));
    for ([_]Str{ "ndots:1\nnameserver 8.8.8.8", "rotate #", "attempts:", "a;b" }) |bad|
        try t.expectError(error.InvalidDNSOption, validateOption(bad));
    const many: [nameservers_max + 1]Str = @splat("127.0.0.1");
    try t.expectError(error.TooManyDNSSettings, (Config{ .nameservers = &many }).validate());
    try t.expect(conflicts("/etc/resolv.conf"));
    try t.expect(!conflicts("/etc/hosts"));
}
