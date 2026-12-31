const std = @import("std");
const Str = []const u8;

pub const mask = [4]u8{ 255, 255, 252, 0 };
// Reserve the final usable /22 address outside the 1000 slot range.
pub const vip = [4]u8{ 10, 74, 3, 254 };
comptime {
    std.debug.assert(addresses.len + 1 < 1022);
}
pub fn subnet(lane: u8) u8 {
    return if (lane == 0) 74 else 75 + lane;
}

pub fn endpoint(slot: usize, lane: u8) [4]u8 {
    var ip = addresses[slot];
    ip[1] = subnet(lane);
    return ip;
}

pub const gateway = [4]u8{ 10, 74, 0, 1 };
pub const addresses = blk: {
    @setEvalBranchQuota(5000);
    var table: [@import("../transport/slots.zig").max][4]u8 = undefined;
    for (&table, 0..) |*ip, i| ip.* = .{ 10, 74, @intCast((i + 2) >> 8), @truncate(i + 2) };
    break :blk table;
};

// RFC 1123 §2.1. Standalone service hostnames use a single label.
pub fn valid(name: Str) bool {
    if (name.len == 0 or name.len > 63 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return !std.ascii.eqlIgnoreCase(name, "localhost");
}

// Compose service identifiers permit underscores and dotted names.
// Keep the existing setup record's 63-byte total bound. Empty labels,
// scope markers and special-use localhost names cannot be advertised.
pub fn validName(name: Str) bool {
    if (name.len == 0 or name.len > 63) return false;
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |part| {
        if (part.len == 0 or part[0] == '-' or part[part.len - 1] == '-') return false;
        for (part) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
        if (labels.peek() == null and std.ascii.eqlIgnoreCase(part, "localhost")) return false;
    }
    return true;
}

// The first matching slot owns the cursor for its group. No names or
// addresses survive a lookup, so slot reuse can only affect ordering.
// The private setup datagram carries a service label, an optional container
// label and explicit aliases, all NUL-separated and bound to the same slot.
pub const aliases_max = 8;
// A Compose one-off may add its service name alongside all user aliases.
pub const extra_names_max = aliases_max + 1;
// Wick guest setup protocol. A SOH separates public NUL-delimited names
// from private container:alias pairs. Only the querying slot's pairs apply.
// Compose expands each configured target into up to three DNS aliases.
pub const link_max = 24;
pub const labels_max = 63 + 1 + 65 + extra_names_max * 67 + link_max * 129;

// Link targets may exceed the public name budget. Such names
// carry an @ marker in the fallback slot and never match public DNS.
pub fn validTarget(name: Str) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    }
    return true;
}

pub fn validLink(pair: Str) bool {
    const colon = std.mem.findScalar(u8, pair, ':') orelse return false;
    return validTarget(pair[0..colon]) and validName(pair[colon + 1 ..]);
}

fn privateLinks(labels: Str) Str {
    const split = std.mem.findScalar(u8, labels, 1) orelse return "";
    return labels[split + 1 ..];
}

// The first label is the primary service, the second a fallback container
// name, and the remaining labels are explicit network aliases.
pub fn validLabels(labels: Str) bool {
    if (labels.len > labels_max) return false;
    const public = std.mem.sliceTo(labels, 1);
    var count: usize = 0;
    if (public.len != labels.len) {
        var pairs = std.mem.splitScalar(u8, privateLinks(labels), 0);
        while (pairs.next()) |pair| {
            count += 1;
            if (count > link_max or !validLink(pair)) return false;
        }
        count = 0;
    }
    var names = std.mem.splitScalar(u8, public, 0);
    while (names.next()) |name| {
        if (count == 1 and std.mem.startsWith(u8, name, "@")) {
            if (!validTarget(name[1..])) return false;
        } else if (count >= 2) {
            if (parseAlias(name) == null) return false;
        } else if (!validName(name)) return false;
        count += 1;
        if (count > extra_names_max + 2) return false;
    }
    return true;
}

// Wick private setup protocol. Only explicit labels may have a two-digit
// hexadecimal bridge mask. Ordinary Docker aliases never accept a prefix.
const Alias = struct { name: Str, bits: u8 = 0xff };

pub fn parseAlias(raw: Str) ?Alias {
    if (validName(raw)) return .{ .name = raw };
    if (raw.len < 4 or raw[2] != ':' or !validName(raw[3..])) return null;
    if (!std.ascii.isHex(raw[0]) or !std.ascii.isHex(raw[1])) return null;
    const bits = std.fmt.parseInt(u8, raw[0..2], 16) catch return null;
    if (bits == 0) return null;
    return .{ .name = raw[3..], .bits = bits };
}

pub const Aliases = struct {
    bytes: [extra_names_max * 67]u8 = @splat(0),
    len: usize = 0,
    count: usize = 0,

    pub fn append(self: *Aliases, alias: Str) !void {
        if (!validName(alias)) return error.InvalidAlias;
        try self.store(alias);
    }

    pub fn appendScoped(self: *Aliases, raw: Str, membership: u8) !void {
        const alias = parseAlias(raw) orelse return error.InvalidAlias;
        if (alias.name.len != raw.len and (alias.bits == membership or alias.bits & ~membership != 0)) return error.InvalidAlias;
        try self.store(raw);
    }

    fn store(self: *Aliases, alias: Str) !void {
        var existing = std.mem.splitScalar(u8, self.slice(), 0);
        while (existing.next()) |name| {
            if (std.ascii.eqlIgnoreCase(name, alias)) return;
        }
        if (self.count == extra_names_max) return error.TooManyAliases;
        if (self.len != 0) {
            self.bytes[self.len] = 0;
            self.len += 1;
        }
        @memcpy(self.bytes[self.len..][0..alias.len], alias);
        self.len += alias.len;
        self.count += 1;
    }

    pub fn slice(self: *const Aliases) Str {
        return self.bytes[0..self.len];
    }
};

fn matchingSlots(names: []const Str, query: Str, matches: *[addresses.len]u16) usize {
    return matchScoped(names, query, matches, null);
}

pub const Addresses = [8]u32;

pub fn laneAddress(custom: []const Addresses, index: usize, lane: u3) [4]u8 {
    if (custom.len != 0 and custom[index][lane] != 0) return @import("ipam.zig").bytes(custom[index][lane]);
    return endpoint(index, lane);
}

pub const Routes = struct {
    custom: []const Addresses = &.{},
    client: u8,
    memberships: []const u8,
    resolved: [][4]u8,
};

fn matchingAlias(parts: *std.mem.SplitIterator(u8, .scalar), query: Str, index: usize, routes: ?Routes) bool {
    while (parts.next()) |raw| {
        const alias = parseAlias(raw) orelse continue;
        if (!std.ascii.eqlIgnoreCase(alias.name, query)) continue;
        if (raw.len == alias.name.len) return true;
        const table = routes orelse continue;
        const shared = table.client & table.memberships[index] & alias.bits;
        if (shared == 0) continue;
        table.resolved[index] = laneAddress(table.custom, index, @intCast(@ctz(shared)));
        return true;
    }
    return false;
}

fn matchScoped(names: []const Str, query: Str, matches: *[addresses.len]u16, routes: ?Routes) usize {
    var count: usize = 0;
    var fallback: ?u16 = null;
    for (names, 0..) |labels, i| {
        var parts = std.mem.splitScalar(u8, std.mem.sliceTo(labels, 1), 0);
        const service = parts.first();
        const container = parts.next() orelse "";
        if (std.ascii.eqlIgnoreCase(container, query)) fallback = @intCast(i);
        if (std.ascii.eqlIgnoreCase(service, query) or matchingAlias(&parts, query, i, routes)) {
            matches[count] = @intCast(i);
            count += 1;
        }
    }
    if (count != 0) return count;
    matches[0] = fallback orelse return 0;
    return 1;
}

// Membership, readiness and current addresses have already been filtered
// by the bridge. Resolve targets afresh so retired slots lose their links.
fn linkedSlots(names: []const Str, client: Str, query: Str, matches: *[addresses.len]u16) ?usize {
    const links = privateLinks(client);
    if (links.len == 0) return null;
    var targets: [link_max]Str = @splat("");
    var used: usize = 0;
    var pairs = std.mem.splitScalar(u8, links, 0);
    while (pairs.next()) |pair| {
        const split = std.mem.findScalar(u8, pair, ':') orelse return 0;
        if (!std.ascii.eqlIgnoreCase(pair[split + 1 ..], query)) continue;
        if (used == targets.len) return 0;
        targets[used] = pair[0..split];
        used += 1;
    }
    if (used == 0) return null;
    var count: usize = 0;
    for (names, 0..) |labels, index| {
        var parts = std.mem.splitScalar(u8, std.mem.sliceTo(labels, 1), 0);
        _ = parts.first();
        const fallback = parts.next() orelse continue;
        const container = std.mem.cutPrefix(u8, fallback, "@") orelse fallback;
        for (targets[0..used]) |target| {
            if (!std.ascii.eqlIgnoreCase(container, target)) continue;
            matches[count] = @intCast(index);
            count += 1;
            break;
        }
    }
    return count;
}

pub const Rotation = struct {
    next: [addresses.len]u16 = @splat(0),
};

// RFC 1035 §§4.1–4.2. One uncompressed IN question over UDP. Strip
// additional records (including EDNS). Never forward or cache a lookup.
pub fn answer(rotation: *Rotation, packet: *[512]u8, size: usize, names: []const Str) ?Str {
    return resolve(rotation, packet, size, names, "");
}

pub fn resolve(
    rotation: *Rotation,
    packet: *[512]u8,
    size: usize,
    names: []const Str,
    virtual: Str,
) ?Str {
    return scoped(rotation, packet, size, names, virtual, null, "");
}

pub fn scoped(rotation: *Rotation, packet: *[512]u8, size: usize, names: []const Str, virtual: Str, routes: ?Routes, client: Str) ?Str {
    if (routes) |r| if (r.memberships.len != names.len or r.resolved.len != names.len or (r.custom.len != 0 and r.custom.len != names.len)) return null;
    if (size > packet.len or names.len > addresses.len) return null;
    var decoded: [256:0]u8 = undefined;
    const question = @import("question.zig").local(packet[0..size], &decoded) orelse return null;
    const end = question.end;
    const kind = question.kind;
    const query = decoded[0..question.name_len];
    if (!validName(query)) return null;
    const is_virtual = std.ascii.eqlIgnoreCase(virtual, query);
    var matches: [addresses.len]u16 = undefined;
    const links = linkedSlots(names, client, query, &matches);
    const count = links orelse matchScoped(names, query, &matches, routes);
    // Leave a qualified miss untouched for the existing forwarding or
    // internal-network refusal path. A retired private link stays local.
    if (!is_virtual and count == 0 and links == null and question.qualified) return null;
    packet[2] |= 0x84;
    packet[3] = 0;
    @memset(packet[10..12], 0);
    if (is_virtual) {
        if (kind != 1) return packet[0..end];
        packet[7] = 1;
        record(packet, end, vip);
        return packet[0 .. end + 16];
    }
    if (count != 0 and kind != 1) return packet[0..end];
    if (count == 0) {
        packet[3] = 3;
        return packet[0..end];
    }
    const cursor = &rotation.next[matches[0]];
    const first = cursor.* % count;
    cursor.* = @intCast((first + 1) % count);
    // Return a rotating subset when the full set exceeds one UDP packet.
    // Each compressed A record is exactly 16 bytes and has zero TTL.
    const records = @min(count, (packet.len - end) / 16);
    packet[7] = @intCast(records);
    for (0..records) |i| {
        const at = end + i * 16;
        const slot = matches[(first + i) % count];
        record(packet, at, if (routes) |r| r.resolved[slot] else endpoint(slot, 0));
    }
    return packet[0 .. end + records * 16];
}

fn record(packet: *[512]u8, at: usize, ip: [4]u8) void {
    @memcpy(packet[at..][0..12], &[_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 0, 0, 4 });
    @memcpy(packet[at + 12 ..][0..4], &ip);
}

test "guest DNS bounds questions and retires records on slot reuse" {
    const t = std.testing;
    var rotation = Rotation{};
    const query = "\x77\x12\x01\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x03Api\x00\x00\x01\x00\x01";
    var buf: [512]u8 = undefined;
    @memcpy(buf[0..query.len], query);
    const names = &[_]Str{ "db", "api" };
    for (0..query.len) |size| try t.expect(answer(&rotation, &buf, size, names) == null);
    const result = answer(&rotation, &buf, query.len, names).?;
    try t.expectEqualSlices(u8, &addresses[1], result[query.len + 12 ..]);
    try t.expect(answer(&rotation, &buf, result.len, names) == null);
    @memcpy(buf[0..query.len], query);
    const virtual = resolve(&rotation, &buf, query.len, names, "api").?;
    try t.expectEqual(1, virtual[7]);
    try t.expectEqualSlices(u8, &vip, virtual[query.len + 12 ..]);
    @memcpy(buf[0..query.len], query);
    buf[query.len - 3] = 28;
    try t.expectEqual(query.len, resolve(&rotation, &buf, query.len, names, "api").?.len);
    try t.expect(buf[3] == 0 and buf[7] == 0);
    @memcpy(buf[0..query.len], query);
    buf[query.len - 3] = 28;
    try t.expectEqual(query.len, answer(&rotation, &buf, query.len, names).?.len);
    try t.expect(buf[3] == 0 and buf[7] == 0);
    @memcpy(buf[0..query.len], query);
    try t.expect(answer(&rotation, &buf, query.len, &.{ "db", "new" }).?[3] == 3);
    @memcpy(buf[0..query.len], query);
    buf[12] = 0xc0;
    try t.expect(answer(&rotation, &buf, query.len, names) == null);
    for ([_]Str{ "", "-a", "a-", "localhost", "a.b", &@as([64]u8, @splat('x')) }) |name| try t.expect(!valid(name));
}

test "DNS rotates each service independently and bounds large groups" {
    const t = std.testing;
    const query = "\x77\x12\x01\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++
        "\x03Api\x00\x00\x01\x00\x01";
    var buf: [512]u8 = undefined;
    var rotation = Rotation{};
    const names = [_]Str{ "dbx", "api", "dbx", "API", "", "api" };
    for ([_]usize{ 1, 3, 5, 1 }) |slot| {
        @memcpy(buf[0..query.len], query);
        const reply = answer(&rotation, &buf, query.len, &names).?;
        try t.expectEqual(3, reply[7]);
        try t.expectEqualSlices(u8, &addresses[slot], reply[query.len + 12 ..][0..4]);
        @memcpy(buf[0..query.len], query);
        @memcpy(buf[13..16], "dbx");
        try t.expectEqual(2, answer(&rotation, &buf, query.len, &names).?[7]);
    }
    const full: [addresses.len]Str = @splat("api");
    for (0..full.len) |slot| {
        @memcpy(buf[0..query.len], query);
        const reply = answer(&rotation, &buf, query.len, &full).?;
        try t.expectEqual(30, reply[7]);
        try t.expectEqualSlices(u8, &addresses[slot], reply[query.len + 12 ..][0..4]);
    }
}

test "custom DNS labels follow slots and cannot shadow services" {
    const t = std.testing;
    var matches: [addresses.len]u16 = undefined;
    try t.expect(validLabels("search\x00es"));
    for ([_]Str{ "\x00es", "search\x00", "search\x00bad..name" }) |labels|
        try t.expect(!validLabels(labels));
    try t.expectEqual(1, matchingSlots(&.{ "search\x00es", "other" }, "ES", &matches));
    try t.expectEqual(0, matches[0]);
    try t.expectEqual(1, matchingSlots(&.{ "search\x00es", "es" }, "es", &matches));
    try t.expectEqual(1, matches[0]);
    try t.expectEqual(0, matchingSlots(&.{ "search", "other" }, "es", &matches));
}

test "explicit aliases share DNS records and retire with the container" {
    const t = std.testing;
    var aliases: Aliases = .{};
    try aliases.append("web");
    try aliases.append("WEB");
    try aliases.append("api");
    try t.expectEqualStrings("web\x00api", aliases.slice());
    try t.expectError(error.InvalidAlias, aliases.append("bad..name"));
    try t.expect(validLabels("one\x00one\x00web\x00api"));
    var matches: [addresses.len]u16 = undefined;
    try t.expectEqual(2, matchingSlots(&.{ "api", "one\x00one\x00web\x00api" }, "API", &matches));
    try t.expectEqualSlices(u16, &.{ 0, 1 }, matches[0..2]);
    try t.expectEqual(1, matchingSlots(&.{ "api", "" }, "API", &matches));
    try t.expectEqual(0, matchingSlots(&.{ "api", "" }, "web", &matches));
}

test "links are private to the caller, rotate across replicas and retire with targets" {
    const t = std.testing;
    const client = "app\x00demo-app-1\x01demo-db-1:sql\x00demo-db-2:sql";
    try t.expect(validLabels(client));
    for ([_]Str{ "app\x01", "app\x01bad", "app\x01db:", "app\x01db:localhost", "app\x01db:sql\x01bad" }) |bad|
        try t.expect(!validLabels(bad));
    var names = [_]Str{ client, "db\x00demo-db-1", "db\x00demo-db-2", "other\x00demo-other-1" };
    const query = "\x77\x12\x01\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x03SQL\x00\x00\x01\x00\x01";
    var buf: [512]u8 = @splat(0);
    var rotation: Rotation = .{};
    for (1..3) |index| {
        @memcpy(buf[0..query.len], query);
        const reply = scoped(&rotation, &buf, query.len, &names, "", null, client).?;
        try t.expectEqual(2, reply[7]);
        try t.expectEqualSlices(u8, &addresses[index], reply[query.len + 12 ..][0..4]);
    }
    @memcpy(buf[0..query.len], query);
    try t.expectEqual(3, scoped(&rotation, &buf, query.len, &names, "", null, names[3]).?[3]);
    names[1] = "db\x00@demo_db_1";
    try t.expect(validLabels(names[1]));
    var matches: [addresses.len]u16 = @splat(0);
    try t.expectEqual(1, linkedSlots(&names, "app\x00app-1\x01demo_db_1:sql", "sql", &matches).?);
    try t.expectEqual(1, matches[0]);
    names[1] = "";
    names[2] = "db\x00other-db-1";
    @memcpy(buf[0..query.len], query);
    try t.expectEqual(3, scoped(&rotation, &buf, query.len, &names, "", null, client).?[3]);
}

test "bridge-local aliases route only to matching shared endpoints" {
    const t = std.testing;
    const names = [_]Str{ "worker\x00box\x0002:api", "reader" };
    try t.expect(validLabels(names[0]));
    for ([_]Str{ "00:api", "03:bad..name", "zz:api", "02:" }) |bad| try t.expect(parseAlias(bad) == null);
    var aliases = Aliases{};
    try t.expectError(error.InvalidAlias, aliases.append("02:api"));
    try t.expectError(error.InvalidAlias, aliases.appendScoped("02:api", 1));
    try aliases.appendScoped("02:api", 3);
    const query = "\x77\x12\x01\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x03Api\x00\x00\x01\x00\x01";
    var rotation = Rotation{};
    for ([_]u8{ 1, 2, 3 }) |bits| {
        var buf: [512]u8 = @splat(0);
        @memcpy(buf[0..query.len], query);
        var ips = [_][4]u8{ endpoint(0, 0), endpoint(1, 0) };
        var custom: [2]Addresses = @splat(@splat(0));
        if (bits == 3) custom[0][1] = 0xac1c0007;
        const reply = scoped(&rotation, &buf, query.len, &names, "", .{ .custom = &custom, .client = bits, .memberships = &.{ 3, bits }, .resolved = &ips }, names[1]).?;
        if (bits == 1) {
            try t.expectEqual(3, reply[3]);
        } else if (bits == 3) {
            try t.expectEqualSlices(u8, &.{ 172, 28, 0, 7 }, reply[query.len + 12 ..]);
        } else try t.expectEqualSlices(u8, &endpoint(0, 1), reply[query.len + 12 ..]);
    }
}

test "qualified Compose records precede forwarding and preserve unknown questions" {
    const t = std.testing;
    const names = [_]Str{ "db_worker\x00demo-db-1\x0002:db.internal", "api.test\x00front_end\x01demo-db-1:sql.dev" };
    for (names) |labels| try t.expect(validLabels(labels));
    for ([_]Str{ ".db", "db.", "db..dev", "db.-private", "db.localhost", "01:db", "bad/name" }) |bad|
        try t.expect(!validName(bad));
    const header = "\x77\x12\x01\x00\x00\x01\x00\x00\x00\x00\x00\x01";
    const tail = "\x00\x00\x01\x00\x01";
    var rotation = Rotation{};
    var ips = [_][4]u8{ endpoint(0, 0), endpoint(1, 0) };
    const routes = Routes{ .client = 3, .memberships = &.{ 3, 3 }, .resolved = &ips };
    for ([_]Str{ "\x09db_worker", "\x03Api\x04Test", "\x09front_end", "\x03SQL\x03dev", "\x02DB\x08internal" }, [_]usize{ 0, 1, 1, 0, 0 }, [_]u3{ 0, 0, 0, 0, 1 }) |key, slot, lane| {
        var buf: [512]u8 = undefined;
        const packet = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ header, key, tail });
        const reply = scoped(&rotation, &buf, packet.len, &names, "", routes, names[1]).?;
        try t.expectEqualSlices(u8, &endpoint(slot, lane), reply[packet.len + 12 ..]);
    }
    // A scoped alias on the other lane must not answer locally.
    const other = header ++ "\x02db\x08internal" ++ tail;
    var hidden: [512]u8 = undefined;
    @memcpy(hidden[0..other.len], other);
    const isolated = Routes{ .client = 1, .memberships = &.{ 3, 1 }, .resolved = &ips };
    try t.expect(scoped(&rotation, &hidden, other.len, &names, "", isolated, names[1]) == null);
    try t.expectEqualStrings(other, hidden[0..other.len]);
    // A private link whose target exited must never be forwarded.
    const link = header ++ "\x03sql\x03dev" ++ tail;
    @memcpy(hidden[0..link.len], link);
    const missing = scoped(&rotation, &hidden, link.len, &.{ "", names[1] }, "", routes, names[1]).?;
    try t.expectEqual(3, missing[3]);
    const external = header ++ "\x03www\x07example" ++ tail;
    var buf: [512]u8 = undefined;
    @memcpy(buf[0..external.len], external);
    try t.expect(scoped(&rotation, &buf, external.len, &names, "", routes, names[1]) == null);
    try t.expectEqualStrings(external, buf[0..external.len]);
}

test "private setup bounds expanded Compose link aliases" {
    const t = std.testing;
    var storage: [labels_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writer.writeAll("web\x00demo-web-1\x01db:sql");
    for (1..link_max) |_| try writer.writeAll("\x00db:sql");
    try t.expect(validLabels(writer.buffered()));
    try writer.writeAll("\x00db:overflow");
    try t.expect(!validLabels(writer.buffered()));
}
