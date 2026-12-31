// Docker Compose v5.8.1 cmd/compose/create.go Apply and pkg/compose/pull.go
// mustPull. Refresh before reconciliation because tags can move.
const std = @import("std");
const pulls = @import("pulls.zig");
const Map = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const eq = std.mem.eql;

pub const Policy = enum {
    always,
    missing,
    never,
    build,

    pub fn parse(raw: Str) !Policy {
        if (eq(u8, raw, "if_not_present")) return .missing;
        return std.meta.stringToEnum(Policy, raw) orelse error.Usage;
    }
};

// Compose-go v2.17.0 types.ServiceConfig.GetPullPolicy and the pinned
// schema's pull_policy pattern. pull_refresh_after is a separate string
// preserved in config, not the interval used by Compose.
pub fn interval(raw: Str) !?u64 {
    if (eq(u8, raw, "daily")) return std.time.ns_per_day;
    if (eq(u8, raw, "weekly")) return 7 * std.time.ns_per_day;
    if (eq(u8, raw, "refresh")) return 0;
    var rest = std.mem.cutPrefix(u8, raw, "every_") orelse return null;
    if (rest.len == 0) return error.UnsupportedPullPolicy;
    var total: u64 = 0;
    while (rest.len != 0) {
        const end = std.mem.findNone(u8, rest, "0123456789") orelse return error.UnsupportedPullPolicy;
        const count = std.fmt.parseInt(u64, rest[0..end], 10) catch return error.UnsupportedPullPolicy;
        const scale: u64 = switch (rest[end]) {
            'w' => 7 * std.time.ns_per_day,
            'd' => std.time.ns_per_day,
            'h' => std.time.ns_per_hour,
            'm' => std.time.ns_per_min,
            's' => std.time.ns_per_s,
            else => return error.UnsupportedPullPolicy,
        };
        total +|= count *| scale;
        if (total > std.math.maxInt(i64)) return error.UnsupportedPullPolicy;
        rest = rest[end + 1 ..];
    }
    return total;
}

pub fn due(raw: Str, image: @import("wire.zig").Image) !bool {
    const delay = try interval(raw) orelse return eq(u8, raw, "always");
    if (image.digest == null or delay == 0) return true;
    const age = image.tag_age_ns orelse return true;
    return age > delay;
}

pub fn apply(arena: Allocator, services: Map, override: ?Policy) !void {
    const policy = override orelse return;
    for (services.values()) |*item| {
        const effective = if (policy == .build and !item.object.contains("build"))
            Policy.never
        else
            policy;
        try item.object.put(arena, "pull_policy", .{ .string = @tagName(effective) });
    }
}

pub fn jobs(
    arena: Allocator,
    services: Map,
    images: []const @import("wire.zig").Image,
    options: @import("bake.zig").Options,
    override: ?Policy,
) ![]pulls.Job {
    if (services.count() != images.len) return error.MissingImageStatus;
    var result: std.ArrayList(pulls.Job) = .empty;
    for (services.keys(), services.values(), images) |name, item, image| {
        const service = item.object;
        if (@import("replicas.zig").count(service) == 0) continue;
        // An implicit build tag is never a registry target.
        if (!service.contains("image")) continue;
        const buildable = service.contains("build");
        if (buildable and options.mode == .force) continue;
        const raw = service.get("pull_policy") orelse continue;
        // Preserve the local-first default for builds. An explicit CLI
        // missing policy may fetch a published buildable image before building.
        const pull_missing = override != null and buildable and image.digest == null and
            eq(u8, raw.string, "missing");
        if (!pull_missing and !try due(raw.string, image)) continue;
        const fallback = buildable and options.mode != .never;
        for (result.items) |*job| {
            if (!eq(u8, image.name, job.image)) continue;
            job.allow_failure = job.allow_failure and fallback;
            break;
        } else {
            try result.append(arena, .{
                .image = image.name,
                .service = name,
                .allow_failure = fallback,
            });
        }
    }
    return result.items;
}

pub fn describe(jobs_list: []const pulls.Job, out: *std.Io.Writer) !void {
    for (jobs_list) |job| try out.print("pull {s}\n", .{job.image});
    try out.writeAll("replan after pull\n");
}

test "startup refresh deduplicates images and only permits a configured build fallback" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try @import("model.zig").normalize(arena,
        \\services:
        \\  buildable: {image: alpine, build: ., pull_policy: always}
        \\  consumer: {image: alpine, pull_policy: always}
        \\  implicit: {build: ., pull_policy: always}
        \\  disabled: {image: busybox, scale: 0, pull_policy: always}
    , .{ .fallback = "probe" });
    const services = project.object.get("services").?.object;
    const Image = @import("wire.zig").Image;
    const images = [_]Image{
        .{ .name = "alpine", .digest = null },
        .{ .name = "alpine", .digest = null },
        .{ .name = "probe-implicit", .digest = null },
        .{ .name = "busybox", .digest = null },
    };
    const shared = try jobs(arena, services, &images, .{}, null);
    try t.expectEqual(1, shared.len);
    try t.expect(!shared[0].allow_failure);
    const force = try jobs(arena, services, &images, .{ .mode = .force }, null);
    try t.expectEqual(1, force.len);
    try t.expectEqualStrings("consumer", force[0].service.?);
    try apply(arena, services, .missing);
    const optional = try jobs(arena, services, &images, .{}, .missing);
    try t.expectEqual(1, optional.len);
    try t.expect(optional[0].allow_failure);
    const required = try jobs(arena, services, &images, .{ .mode = .never }, .missing);
    try t.expectEqual(1, required.len);
    try t.expect(!required[0].allow_failure);
    try apply(arena, services, .build);
    const consumer = services.get("consumer").?.object;
    try t.expectEqualStrings("never", consumer.get("pull_policy").?.string);
    try t.expectEqual(0, (try jobs(arena, services, &images, .{}, .build)).len);
}

test "refresh windows compare tag age, including missing and unknown tags" {
    const t = std.testing;
    const day = std.time.ns_per_day;
    try t.expectEqual(day, (try interval("daily")).?);
    try t.expectEqual(7 * day, (try interval("weekly")).?);
    try t.expectEqual(9 * day + 3723 * std.time.ns_per_s, (try interval("every_1w2d1h2m3s")).?);
    for ([_]Str{ "every_", "every_d", "every_2", "every_1h2", "every_1ms", "every_9999999999w" }) |raw|
        try t.expectError(error.UnsupportedPullPolicy, interval(raw));
    var cached = @import("wire.zig").Image{ .name = "alpine:3", .digest = "cached", .tag_age_ns = day };
    try t.expect(!try due("daily", cached));
    try t.expect(try due("refresh", cached));
    cached.tag_age_ns = day + 1;
    try t.expect(try due("every_24h", cached));
    try t.expect(!try due("weekly", cached));
    cached.tag_age_ns = null;
    try t.expect(try due("weekly", cached));
    cached.digest = null;
    cached.tag_age_ns = 0;
    try t.expect(try due("daily", cached));
}

test "startup honors the shortest due interval and explicit overrides" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const project = try @import("model.zig").normalize(arena,
        \\services:
        \\  a: {image: alpine:3, pull_policy: daily}
        \\  b: {image: alpine:3, pull_policy: every_1h}
        \\  c: {image: alpine:3, pull_policy: weekly}
    , .{ .fallback = "demo" });
    const services = project.object.get("services").?.object;
    const images: [3]@import("wire.zig").Image = @splat(.{
        .name = "alpine:3",
        .digest = "local",
        .tag_age_ns = 2 * std.time.ns_per_hour,
    });
    const pending = try jobs(arena, services, &images, .{}, null);
    try t.expectEqual(1, pending.len);
    try t.expectEqualStrings("b", pending[0].service.?);
    try apply(arena, services, .never);
    try t.expectEqual(0, (try jobs(arena, services, &images, .{}, .never)).len);
}
