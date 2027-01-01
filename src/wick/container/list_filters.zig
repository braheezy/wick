// Docker Engine v1.52 ContainerList. Moby v28.5.1 daemon/list.go,
// foldFilter, portOp and includeContainerInList. Strings borrow the request arena.
const std = @import("std");
const Server = @import("../server.zig");
const Self = @This();
const Str = []const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub const Kind = enum { label, status, name, id, ancestor, network, volume, exited, health, publish, expose, before, since, isolation, @"is-task" };
const Rule = struct {
    kind: Kind,
    value: Str,
    low: u16 = 0,
    high: u16 = 0,
    time_ns: i96 = 0,
};

rules: [32]Rule = undefined,
len: usize = 0,
required: std.EnumSet(Kind) = .empty,

pub fn add(self: *Self, kind: Kind, value: Str) !void {
    if (value.len == 0 or self.len == self.rules.len) return error.UnsupportedListFilter;
    var rule = Rule{ .kind = kind, .value = value };
    switch (kind) {
        .label, .status => unreachable,
        .before, .since => if (self.required.contains(kind)) return error.UnsupportedListFilter,
        .publish, .expose => try parsePorts(&rule),
        .exited => rule.low = try std.fmt.parseInt(u16, value, 10),
        .health => if (!oneOf(value, &.{ "none", "starting", "healthy", "unhealthy" })) return error.UnsupportedListFilter,
        .@"is-task" => if (!oneOf(value, &.{ "true", "false", "0", "1" })) return error.UnsupportedListFilter,
        .isolation => if (!oneOf(value, &.{ "default", "process", "hyperv" })) return error.UnsupportedListFilter,
        else => {},
    }
    self.rules[self.len] = rule;
    self.len += 1;
    // Moby treats the two port lists as alternatives.
    self.required.insert(group(kind));
}

fn group(kind: Kind) Kind {
    return if (kind == .expose) .publish else kind;
}

fn oneOf(value: Str, options: []const Str) bool {
    for (options) |option| if (eq(value, option)) return true;
    return false;
}

fn parsePorts(rule: *Rule) !void {
    var parts = std.mem.splitScalar(u8, rule.value, '/');
    const range = parts.first();
    const protocol = parts.next() orelse "tcp";
    if (parts.next() != null or !oneOf(protocol, &.{ "tcp", "udp", "sctp" })) return error.InvalidPort;
    var limits = std.mem.splitScalar(u8, range, '-');
    rule.low = try std.fmt.parseInt(u16, limits.first(), 10);
    rule.high = if (limits.next()) |end| try std.fmt.parseInt(u16, end, 10) else rule.low;
    if (limits.next() != null or rule.low == 0 or rule.high < rule.low) return error.InvalidPort;
    rule.value = protocol;
}

pub fn resolve(self: *Self, slots: []const *const Server) !void {
    for (self.rules[0..self.len]) |*rule| {
        if (rule.kind != .before and rule.kind != .since) continue;
        var found: ?i96 = null;
        const name = std.mem.cutPrefix(u8, rule.value, "/") orelse rule.value;
        for (slots) |slot| {
            if (slot.state == .empty) continue;
            const d = &slot.detached;
            if (!eq(d.name[0..d.name_len], name) and !std.mem.startsWith(u8, &slot.identity, rule.value)) continue;
            if (found != null) return error.AmbiguousContainer;
            found = d.created_ns;
        }
        rule.time_ns = found orelse return error.UnknownContainer;
    }
}

// Engine v1.52 NetworkList. Docker Compose resolves external networks
// by name and checks the exact result before attaching an endpoint.
pub fn matchesNetwork(self: *const Self, name: Str, id: Str) bool {
    var missing = self.required;
    for (self.rules[0..self.len]) |rule| {
        const accepted = switch (rule.kind) {
            .id => std.mem.startsWith(u8, id, rule.value),
            .name => pattern(rule.value, name, false),
            else => return false,
        };
        if (accepted) missing.remove(rule.kind);
    }
    return missing.count() == 0;
}

pub fn matches(self: *const Self, slot: *const Server) bool {
    var missing = self.required;
    for (self.rules[0..self.len]) |*rule| {
        const key = group(rule.kind);
        if (missing.contains(key) and match(rule, slot)) missing.remove(key);
    }
    return missing.count() == 0;
}

fn match(rule: *const Rule, slot: *const Server) bool {
    const d = &slot.detached;
    const value = rule.value;
    return switch (rule.kind) {
        .label, .status => unreachable,
        .name => pattern(value, if (d.name_len == 0) &slot.identity else d.name[0..d.name_len], true),
        .id => pattern(value, &slot.identity, false),
        .before => d.created_ns < rule.time_ns,
        .since => d.created_ns > rule.time_ns,
        .exited => slot.state == .exited and slot.exit_code == rule.low,
        .health => eq(value, if (d.probe.len == 0) "none" else @tagName(d.health_state.Status)),
        .network => network(slot, value),
        .volume => volume(slot, value),
        .ancestor => ancestor(slot, value),
        .publish, .expose => port(slot, rule),
        .@"is-task" => eq(value, "false") or eq(value, "0"),
        .isolation => eq(value, "default"),
    };
}

fn network(slot: *const Server, value: Str) bool {
    var buffer: [@import("../compose/wire.zig").network_max]u8 = undefined;
    const net = slot.detached.networks(slot, &buffer);
    return net.contains(value) or std.mem.startsWith(u8, net.id, value);
}

fn volume(slot: *const Server, value: Str) bool {
    const d = &slot.detached;
    for (d.mounts[0..d.mount_count]) |*m| {
        if (eq(m.target[0..m.target_len], value)) return true;
        const source = m.source[0..m.source_len];
        if (!m.bind or std.mem.startsWith(u8, source, "/")) {
            if (eq(source, value)) return true;
        } else if (slot.project) |project| {
            const tail = std.mem.cutPrefix(u8, value, project.path) orelse continue;
            if (source.len == 0 and tail.len == 0) return true;
            if (tail.len > 0 and tail[0] == '/' and eq(tail[1..], source)) return true;
        }
    }
    return false;
}

fn port(slot: *const Server, rule: *const Rule) bool {
    if (slot.state != .running) return false;
    if (rule.kind == .expose) {
        for (slot.detached.exposed.slice()) |target| {
            if (!eq(rule.value, @tagName(target.protocol))) continue;
            if (target.number >= rule.low and target.number <= rule.high) return true;
        }
    }
    for (slot.bindings.slice()) |binding| {
        if (!eq(rule.value, @tagName(binding.protocol))) continue;
        const number = if (rule.kind == .publish) binding.host else binding.guest;
        if (number >= rule.low and number <= rule.high) return true;
    }
    return false;
}

fn ancestor(slot: *const Server, value: Str) bool {
    const Ref = @import("../images/reference.zig").Ref;
    const d = &slot.detached;
    const image = d.image[0..d.image_len];
    if (eq(image, value)) return true;
    const base = if (slot.pool) |pool| &pool.bases[slot.base_index] else &slot.prepared;
    if (base.digest) |*digest| {
        const prefix = std.mem.cutPrefix(u8, value, "sha256:") orelse value;
        if (prefix.len != 0 and std.mem.startsWith(u8, digest, prefix)) return true;
    }
    const requested = Ref.parseName(value) catch return false;
    const actual = Ref.parseName(image) catch return false;
    return eq(requested.name, actual.name) and eq(requested.tag, actual.tag);
}

// Common Docker name selectors without a backtracking regex engine.
pub fn pattern(raw: Str, text: Str, name: bool) bool {
    if (raw.len == 0) return true;
    const start = raw[0] == '^';
    var rest = if (start) raw[1..] else raw;
    if (name) rest = std.mem.cutPrefix(u8, rest, "/") orelse rest;
    const end = std.mem.endsWith(u8, rest, "$");
    if (end) rest = rest[0 .. rest.len - 1];
    var remaining = text;
    var parts = std.mem.splitSequence(u8, rest, ".*");
    var anchored = start;
    while (parts.next()) |part| {
        if (end and parts.peek() == null) {
            if (anchored) return eq(remaining, part);
            return std.mem.endsWith(u8, remaining, part);
        }
        const at = std.mem.indexOf(u8, remaining, part) orelse return false;
        if (anchored and at != 0) return false;
        remaining = remaining[at + part.len ..];
        anchored = false;
    }
    return true;
}

test "container selectors honor anchors and ordered wildcard segments" {
    const t = std.testing;
    try t.expect(pattern("^/web-.*-1$", "web-api-1", true));
    try t.expect(!pattern("^/web-.*-1$", "other-web-api-1", true));
    try t.expect(!pattern("web-.*-1$", "web-api-10", true));
    try t.expect(!pattern("^abc$", "abcdef", false));
    try t.expect(!pattern("abc.*bc", "abc", false));
    try t.expect(pattern(".*", "worker", true));
}

test "ports use inclusive ranges without expanding the range" {
    var filters: Self = .{};
    try filters.add(.publish, "1-65535");
    try filters.add(.expose, "80/tcp");
    try std.testing.expectEqual(1, filters.required.count());
    try std.testing.expectEqual(65535, filters.rules[0].high);
    try std.testing.expectError(error.InvalidPort, filters.add(.publish, "99-80"));
    try std.testing.expectError(error.InvalidPort, filters.add(.expose, "80/tcp/x"));
    try std.testing.expectError(error.Overflow, filters.add(.publish, "65536"));
}
