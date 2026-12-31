// Compose spec 2109aa20 07-volumes.md driver_opts. compose-go v2.17.0
// paths/resolve.go resolves device only for driver local with o=bind.
// Lower only at launch so config and hash retain the logical volume.
const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;
const Map = std.json.ObjectMap;
const eq = std.mem.eql;
const Invalid = error.UnsupportedVolumeDriverOptions;

fn field(map: Map, key: Str) !Str {
    const value = map.get(key) orelse return Invalid;
    if (value != .string or value.string.len == 0 or std.mem.findScalar(u8, value.string, 0) != null) return Invalid;
    return value.string;
}

fn readOnly(flags: Str) !bool {
    if (eq(u8, flags, "bind,ro") or eq(u8, flags, "ro,bind")) return true;
    if (eq(u8, flags, "bind") or eq(u8, flags, "bind,rw") or eq(u8, flags, "rw,bind")) return false;
    return Invalid;
}

pub fn validate(spec: Map) !void {
    const options = spec.get("driver_opts") orelse return;
    if (options != .object or options.object.count() != 3) return Invalid;
    const opts = options.object;
    if (!eq(u8, try field(opts, "type"), "none")) return Invalid;
    const flags = try field(opts, "o");
    _ = try readOnly(flags);
    _ = try field(opts, "device");
}

// Path resolution is independent of whether Wick can mount this volume.
pub fn resolve(a: A, spec: Map, base: @import("paths.zig").Base) !void {
    const driver = spec.get("driver") orelse return;
    if (driver != .string or !eq(u8, driver.string, "local")) return;
    const opts = spec.get("driver_opts") orelse return;
    if (opts != .object) return;
    const flags = opts.object.get("o") orelse return;
    if (flags != .string or !eq(u8, flags.string, "bind")) return;
    const device = opts.object.getPtr("device") orelse return;
    if (device.* != .string or device.string.len == 0) return;
    device.string = try base.path(a, device.string);
}

pub fn rebase(a: A, project: Map, base: @import("paths.zig").Base) !void {
    const volumes = project.get("volumes") orelse return;
    if (volumes != .object) return error.InvalidVolumes;
    for (volumes.object.values()) |volume| {
        if (volume == .object) try resolve(a, volume.object, base);
    }
}

pub fn lower(a: A, services: Map, declared: Map) !void {
    for (services.values()) |service| {
        const list = service.object.get("volumes") orelse continue;
        for (list.array.items) |*item| {
            const mount = item.object;
            if (!eq(u8, mount.get("type").?.string, "volume")) continue;
            const key = mount.get("source") orelse continue;
            const spec = if (mount.contains("run_volume")) mount.get("run_definition") orelse continue else declared.get(key.string) orelse continue;
            const opts = spec.object.get("driver_opts") orelse continue;
            if (spec.object.contains("labels")) return Invalid;
            item.object = try bind(a, mount, opts.object);
        }
    }
}

fn bind(a: A, mount: Map, opts: Map) !Map {
    const path = try field(opts, "device");
    if (!std.fs.path.isAbsolute(path)) return error.InvalidVolumeSource;
    var source = try std.fs.path.resolveAlloc(a, &.{path});
    if (mount.get("volume")) |options| {
        if (options.object.contains("labels")) return Invalid;
        if (options.object.get("subpath")) |sub| {
            try @import("../container/mount.zig").validateSubpath(sub.string);
            source = try std.fs.path.join(a, &.{ source, sub.string });
        }
    }
    // These special bind sources denote guest resources, never host storage.
    if (@import("../container/mount.zig").Guest.parse(source) != null) return error.InvalidVolumeSource;
    var result: Map = .empty;
    try result.put(a, "type", .{ .string = "bind" });
    try result.put(a, "source", .{ .string = source });
    try result.put(a, "target", mount.get("target").?);
    if (mount.contains("read_only") or try readOnly(try field(opts, "o"))) try result.put(a, "read_only", .{ .bool = true });
    // No create_host_path. The existing bind planner and Engine pin this path.
    return result;
}

test "local bind aliases lower after one-off overrides and before volumes_from" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = @import("model.zig");
    const yaml =
        \\services:
        \\  app:
        \\    image: alpine
        \\    volumes: [{type: volume, source: files, target: /src, volume: {subpath: js}}]
        \\  peer: {image: alpine, volumes_from: [app:ro]}
        \\volumes:
        \\  files: {driver: local, driver_opts: {type: none, o: bind, device: ./assets}}
        \\  other: {driver_opts: {type: none, o: "ro,bind", device: /work/other}}
    ;
    const project = try model.normalize(a, yaml, .{ .fallback = "demo", .directory = "/work" });
    for ([_]Str{ "app", "peer" }, 0..) |name, i| {
        const item = project.object.get("services").?.object.get(name).?.object.get("volumes").?.array.items[0].object;
        try t.expectEqualStrings("bind", item.get("type").?.string);
        try t.expectEqualStrings("/work/assets/js", item.get("source").?.string);
        try t.expectEqual(i == 1, item.contains("read_only"));
        try t.expect(!@import("sharing.zig").creates(item));
    }
    const extra = try @import("resources.zig").runVolume(a, "other:/src", "/elsewhere", null);
    const override = try model.normalize(a, yaml, .{ .fallback = "demo", .directory = "/work", .run_volumes = .{ .target = "app", .mounts = &.{extra} } });
    const item = override.object.get("services").?.object.get("app").?.object.get("volumes").?.array.items[0].object;
    try t.expectEqualStrings("/work/other", item.get("source").?.string);
    try t.expect(item.contains("read_only"));
}

test "local volume options reject unsupported drivers and guest resource aliases" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = @import("model.zig");
    const plugin = "services: {web: {image: alpine, volumes: [data:/data]}}\nvolumes: {data: {driver: plugin}}";
    _ = try model.normalize(a, plugin, .{ .fallback = "demo", .scope = .config });
    _ = try model.normalize(a, plugin, .{ .fallback = "demo", .scope = .volumes });
    try t.expectError(error.UnsupportedVolumeDriver, model.normalize(a, plugin, .{ .fallback = "demo" }));
    try t.expectError(error.UnsupportedVolumeDriver, model.normalize(a, plugin, .{ .fallback = "demo", .scope = .remove_volumes }));
    const base = "services: {web: {image: alpine, volumes: [data:/data]}}\nvolumes: {data: {driver: local, driver_opts: {";
    inline for (.{ "type: none, o: bind, device: 42", "type: nfs, o: bind, device: /x", "type: none, o: bind", "type: none, o: bind, device: /x, extra: 1", "type: none, o: rbind, device: /x" }) |bad| {
        try t.expectError(Invalid, model.normalize(a, base ++ bad ++ "}}}", .{ .fallback = "demo" }));
    }
    try t.expectError(error.InvalidVolumeSource, model.normalize(a, base ++ "type: none, o: bind, device: /var/./run/docker.sock}}}", .{ .fallback = "demo" }));
}
