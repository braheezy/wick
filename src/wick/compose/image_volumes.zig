// OCI Image Spec v1.1.1 config.md, Volumes. Compose v5.8.1
// pkg/compose/create.go buildContainerMountOptions reuses anonymous
// storage by destination. Lower image defaults before replica expansion.
const std = @import("std");
const model = @import("model.zig");
const mounts = @import("../container/mount.zig");
const inherited = @import("volumes_from.zig");
const Engine = @import("execute.zig").Engine;
const A = std.mem.Allocator;
const Map = std.json.ObjectMap;
const V = std.json.Value;
const Str = []const u8;

fn less(_: void, lhs: Str, rhs: Str) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

// Keep only owned, validated container paths. Image environment and
// history must not survive the next response or enter the service hash.
fn targets(a: A, body: Str) ![]const Str {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const Inspect = struct { Config: ?struct { Volumes: ?V = null } = null };
    const image = try std.json.parseFromSliceLeaky(Inspect, scratch.allocator(), body, .{ .ignore_unknown_fields = true });
    const config = image.Config orelse return &.{};
    const volumes = config.Volumes orelse return &.{};
    if (volumes != .object or volumes.object.count() > mounts.limit) return error.InvalidImageVolumes;
    const paths = try a.alloc(Str, volumes.object.count());
    for (volumes.object.keys(), volumes.object.values(), paths) |raw, value, *out| {
        if (value != .object or value.object.count() != 0) return error.InvalidImageVolumes;
        const path = std.mem.trimEnd(u8, raw, "/");
        try mounts.Named.validateTarget(path);
        out.* = try a.dupe(u8, path);
    }
    std.mem.sort(Str, paths, {}, less);
    return paths;
}

fn inspect(a: A, engine: *Engine, name: Str) ![]const Str {
    _ = try @import("../images/reference.zig").Ref.parseName(name);
    const route = try std.fmt.allocPrint(a, "/images/{s}/json", .{name});
    return targets(a, try engine.response.request(engine.path, "GET", route, 200));
}

fn covered(service: Map, path: Str) bool {
    if (service.get("volumes")) |items| {
        for (items.array.items) |item| {
            if (std.mem.eql(u8, path, item.object.get("target").?.string)) return true;
        }
    }
    if (service.get("use_api_socket")) |grant| {
        if (grant.bool and std.mem.eql(u8, path, "/var/run/docker.sock")) return true;
    }
    return inherited.configTarget(service, path) or @import("memory_mounts.zig").conflicts(service, path);
}

fn add(a: A, service: *Map, paths: []const Str) !bool {
    var changed = false;
    for (paths) |path| {
        if (covered(service.*, path)) continue;
        const slot = try service.getOrPut(a, "volumes");
        if (!slot.found_existing) slot.value_ptr.* = .{ .array = std.json.Array.init(a) };
        const items = &slot.value_ptr.array;
        if (items.items.len >= mounts.limit) return error.TooManyMounts;
        var mount: Map = .empty;
        try mount.put(a, "type", .{ .string = "volume" });
        try mount.put(a, "target", .{ .string = path });
        try inherited.imageDefault(a, service.*, &mount);
        try items.append(.{ .object = mount });
        changed = true;
    }
    return changed;
}

pub fn apply(a: A, engine: *Engine, project: Map, snapshot: @import("wire.zig").Snapshot) !bool {
    if (!snapshot.image_volumes) return false;
    const services = project.get("services").?.object;
    if (services.count() != snapshot.images.len) return error.InvalidSnapshot;
    var seen: std.StringHashMapUnmanaged([]const Str) = .empty;
    const order = try model.order(services);
    var changed = false;
    for (order[0..services.count()]) |index| {
        const service = &services.values()[index].object;
        if (@import("replicas.zig").count(service.*) == 0) continue;
        if (changed) try inherited.imageProviders(a, services, service);
        const image = snapshot.images[index];
        const digest = image.digest orelse continue;
        const entry = try seen.getOrPut(a, digest);
        if (!entry.found_existing) entry.value_ptr.* = try inspect(a, engine, image.name);
        if (try add(a, service, entry.value_ptr.*)) changed = true;
    }
    return changed;
}

pub fn hook(a: A, engine: *Engine, service: *Map, name: Str) !void {
    _ = try add(a, service, try inspect(a, engine, name));
}

test "image volumes normalize deterministically and respect service storage" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = try targets(a,
        \\{"Config":{"Volumes":{"/tmp":{},"/data/":{},"/app":{},"/config":{}}}}
    );
    try t.expectEqualStrings("/app", paths[0]);
    var service = (try std.json.parseFromSliceLeaky(V, a,
        \\{"volumes":[{"target":"/app","source":"named"}],"tmpfs":["/tmp"],"configs":[{"source":"config"}]}
    , .{})).object;
    try t.expect(try add(a, &service, paths));
    try t.expect(!try add(a, &service, paths));
    const list = service.get("volumes").?.array.items;
    try t.expectEqual(2, list.len);
    try t.expectEqualStrings("/data", list[1].object.get("target").?.string);
    try t.expect(!list[1].object.contains("source"));
    try t.expectError(error.InvalidVolumeTarget, targets(a,
        \\{"Config":{"Volumes":{"/../outside":{}}}}
    ));
    try t.expectError(error.InvalidImageVolumes, targets(a,
        \\{"Config":{"Volumes":{"/data":{"source":"host"}}}}
    ));
}
