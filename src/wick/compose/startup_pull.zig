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
        const policy = try Policy.parse(raw.string);
        // Preserve the local-first default for builds. An explicit CLI
        // missing policy may fetch a published buildable image before building.
        const pull_missing = override != null and buildable and image.digest == null and
            policy == .missing;
        if (policy != .always and !pull_missing) continue;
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
