// Compose v5.8.1 pkg/compose/create.go buildContainerMountOptions and
// Engine v1.52 ContainerInspect.Mounts. Inherit by destination, never by
// list order. Each create lacking a predecessor gets private local storage.
const std = @import("std");
const mounts = @import("../container/mount.zig");
const Engine = @import("execute.zig").Engine;
const Request = @import("plan.zig").Request;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

// Project-scoped named volumes always contain an underscore. Keep the
// opaque ID disjoint from those names and stable across volume protocol changes.
const prefix = "anon";
const anonymous_len = prefix.len + 2 * 10;
const Inspect = struct {
    Id: Str,
    Mounts: []const struct { Type: Str, Name: Str, Destination: Str },
};

fn generated(name: Str) bool {
    if (name.len != anonymous_len or !std.mem.startsWith(u8, name, prefix)) return false;
    for (name[prefix.len..]) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn fresh(arena: Allocator) !Str {
    var random: [10]u8 = undefined;
    std.c.arc4random_buf(&random, random.len);
    const hex = std.fmt.bytesToHex(random, .lower);
    comptime std.debug.assert(prefix.len + hex.len == anonymous_len);
    return arena.dupe(u8, prefix ++ hex);
}

fn inspect(arena: Allocator, engine: *Engine, id: Str) !Inspect {
    var buf: [96]u8 = undefined;
    const route = try std.fmt.bufPrint(&buf, "/containers/{s}/json", .{id});
    const data = try engine.response.request(engine.path, "GET", route, 200);
    const old = try std.json.parseFromSliceLeaky(Inspect, arena, data, .{ .ignore_unknown_fields = true });
    if (!eq(u8, old.Id, id) or old.Mounts.len > mounts.limit) return error.InvalidSnapshot;
    return old;
}

fn source(arena: Allocator, previous: ?Inspect, target: Str) !Str {
    if (previous) |old| {
        for (old.Mounts) |item| {
            if (!eq(u8, item.Destination, target)) continue;
            if (eq(u8, item.Type, "volume") and generated(item.Name)) return arena.dupe(u8, item.Name);
        }
    }
    return fresh(arena);
}

pub fn resolve(arena: Allocator, engine: *Engine, request: *Request, previous_id: ?Str) !void {
    if (request.pending_mounts == null) return;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const old = if (previous_id) |id| try inspect(scratch.allocator(), engine, id) else null;
    const list = try arena.dupe(mounts.Mount, request.mounts_list);
    for (list) |*item| {
        if (item.Source.len != 0) continue;
        std.debug.assert(eq(u8, item.Type, "volume"));
        item.Source = try source(arena, old, item.Target);
    }
    try request.finishMounts(arena, list);
}

// Native compose run always uses --rm. Remove only the one-off's generated
// volumes after the container has released them. The engine checks all pins.
pub fn cleanup(engine: *Engine, list: []const mounts.Mount) void {
    for (list) |item| {
        if (!eq(u8, item.Type, "volume") or !generated(item.Source)) continue;
        const path = "/volumes/";
        var route: [path.len + mounts.name_max]u8 = undefined;
        @memcpy(route[0..path.len], path);
        @memcpy(route[path.len..], item.Source);
        _ = engine.response.request(engine.path, "DELETE", &route, 204) catch |err| {
            if (err == error.RequestRejected and engine.response.status == 404) continue;
            std.log.warn("could not remove anonymous volume {s} ({t})", .{ item.Source, err });
        };
    }
}

test "inherit only anonymous volume mounts at the same destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = try fresh(a);
    try std.testing.expect(generated(name));
    const old = Inspect{ .Id = "old", .Mounts = &.{
        .{ .Type = "volume", .Name = "demo_data", .Destination = "/shared" },
        .{ .Type = "bind", .Name = name, .Destination = "/bind" },
        .{ .Type = "volume", .Name = name, .Destination = "/cache" },
    } };
    try std.testing.expectEqualStrings(name, try source(a, old, "/cache"));
    for ([_]Str{ "/bind", "/shared", "/new" }) |target| {
        const next = try source(a, old, target);
        try std.testing.expect(generated(next) and !eq(u8, next, name));
    }
}

// Compose v5.8.1 pkg/compose/down.go and Engine v1.52 VolumeDelete.
// The runtime project contains only selected services. Capture anonymous
// IDs before removal, while container inspect can still resolve them.
pub fn collect(arena: Allocator, engine: *Engine, project: std.json.ObjectMap, steps: []const @import("plan.zig").Step) ![]const Str {
    var names: std.json.ObjectMap = .empty;
    for (project.get("services").?.object.values()) |service| {
        const list = service.object.get("volumes") orelse continue;
        for (list.array.items) |entry| {
            if (!eq(u8, entry.object.get("type").?.string, "volume")) continue;
            const key = entry.object.get("source") orelse continue;
            const volume = project.get("volumes").?.object.get(key.string).?;
            const name = volume.object.get("name").?.string;
            if (!mounts.validName(name)) return error.InvalidVolumeName;
            try names.put(arena, name, .null);
        }
    }
    for (steps) |step| {
        if (step.action != .remove) continue;
        const old = try inspect(arena, engine, step.id.?);
        for (old.Mounts) |item| {
            if (!eq(u8, item.Type, "volume") or !generated(item.Name)) continue;
            // The next inspect reuses the response buffer.
            try names.put(arena, try arena.dupe(u8, item.Name), .null);
        }
    }
    return names.keys();
}

pub fn removeVolumes(engine: *Engine, names: []const Str, dry: bool, out: *std.Io.Writer) !void {
    for (names) |name| {
        if (!dry) {
            var buf: ["/volumes/".len + mounts.name_max]u8 = undefined;
            const route = try std.fmt.bufPrint(&buf, "/volumes/{s}", .{name});
            _ = engine.response.request(engine.path, "DELETE", route, 204) catch |err| {
                if (err != error.RequestRejected) return err;
                switch (engine.response.status) {
                    404 => continue,
                    409 => {
                        try out.print("keep volume {s} (in use)\n", .{name});
                        continue;
                    },
                    else => return err,
                }
            };
        }
        try out.print("remove volume {s}\n", .{name});
    }
}
