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
    return mounts.anonymousName(name);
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
    // A later provider lookup reuses the response buffer while the
    // consumer's previous mounts may still be needed for other targets.
    const old = try std.json.parseFromSliceLeaky(Inspect, arena, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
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

const Step = @import("plan.zig").Step;
const Snapshot = @import("wire.zig").Snapshot;

fn provider(request: Request, target: Str) ?Str {
    for (request.shared_volumes) |item| {
        if (eq(u8, item.target, target)) return item.producer;
    }
    return null;
}

fn providerNumber(request: Request, name: Str, earlier: []const Step) u16 {
    const parent = request.owner.one_off_service orelse return 1;
    if (!eq(u8, parent, name)) return 1;
    for (earlier) |step| {
        if ((step.action == .create or step.action == .start) and eq(u8, step.service, name)) return step.number;
    }
    return 1;
}

// Producers precede consumers in the plan. Reuse a freshly resolved
// source or inspect a retained replica by its validated project identity.
// Never fall back to a new volume if the expected destination is missing.
fn sharedSource(arena: Allocator, engine: *Engine, request: Request, name: Str, target: Str, earlier: []const Step, snapshot: Snapshot) !Str {
    // Compose v5.8.1 pkg/compose/service_containers.go selects the
    // first canonical name. Managed replicas start at 1. A pre_start
    // hook's implicit parent instead follows the invoking replica.
    const number = providerNumber(request, name, earlier);
    for (earlier) |step| {
        if (step.action != .create or step.number != number or !eq(u8, step.service, name)) continue;
        for (step.request.?.mounts_list) |item| {
            if (eq(u8, item.Target, target) and generated(item.Source)) return item.Source;
        }
        return error.MissingSharedVolume;
    }
    for (snapshot.containers) |container| {
        const owner = container.owner orelse continue;
        if (owner.one_off_service != null or owner.number != number) continue;
        if (!eq(u8, owner.project, request.owner.project) or !eq(u8, owner.service, name)) continue;
        const old = try inspect(arena, engine, container.id);
        for (old.Mounts) |item| {
            if (eq(u8, item.Destination, target) and eq(u8, item.Type, "volume") and generated(item.Name))
                return item.Name;
        }
        return error.MissingSharedVolume;
    }
    return error.MissingVolumeProvider;
}

pub fn resolve(arena: Allocator, engine: *Engine, request: *Request, previous_id: ?Str, earlier: []const Step, snapshot: Snapshot) !void {
    if (request.pending_mounts == null) return;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const old = if (previous_id) |id| try inspect(scratch.allocator(), engine, id) else null;
    const list = try arena.dupe(mounts.Mount, request.mounts_list);
    for (list) |*item| {
        if (item.Source.len != 0) continue;
        std.debug.assert(eq(u8, item.Type, "volume"));
        item.Source = if (provider(request.*, item.Target)) |name|
            try sharedSource(arena, engine, request.*, name, item.Target, earlier, snapshot)
        else
            try source(arena, old, item.Target);
    }
    try request.finishMounts(arena, list);
}

// After attached --rm or failed detached startup, remove only the generated
// volumes after the container has released them. The engine checks all pins.
pub fn cleanup(engine: *Engine, request: Request) void {
    for (request.mounts_list) |item| {
        if (provider(request, item.Target) != null) continue;
        if (!eq(u8, item.Type, "volume") or !generated(item.Source)) continue;
        const path = "/volumes/";
        var route: [path.len + anonymous_len]u8 = undefined;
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

// Engine API v1.52 VolumeInspect. Preflight before any image or container
// mutation. The engine rechecks WickExternal at mount time to close the race.
pub fn checkExternal(arena: Allocator, engine: *Engine, project: std.json.ObjectMap) !void {
    var seen: std.json.ObjectMap = .empty;
    for (project.get("services").?.object.values()) |service| {
        const list = service.object.get("volumes") orelse continue;
        for (list.array.items) |item| {
            const name = @import("resources.zig").externalVolume(project, item.object) orelse continue;
            if ((try seen.getOrPut(arena, name)).found_existing) continue;
            if (seen.count() > mounts.volumes_max) return error.VolumeLimit;
            var buf: [mounts.name_max + 16]u8 = undefined;
            const route = try std.fmt.bufPrint(&buf, "/volumes/{s}", .{name});
            _ = engine.response.request(engine.path, "GET", route, 200) catch |err| {
                if (err == error.RequestRejected and engine.response.status == 404)
                    return error.MissingExternalVolume;
                return err;
            };
        }
    }
}

// Compose 5.8.1 pkg/compose/compose.go actualVolumes. Limit recovery to
// named Compose volumes. Every candidate is inspected again before deletion.
fn actualVolumes(arena: Allocator, engine: *Engine, project: Str) !std.json.ObjectMap {
    const Row = struct { Name: Str, Labels: ?std.json.Value = null };
    const List = struct { Volumes: ?[]const Row };
    const bytes = try engine.response.request(engine.path, "GET", "/volumes", 200);
    const result = try std.json.parseFromSliceLeaky(List, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const rows = result.Volumes orelse return .empty;
    if (rows.len > mounts.volumes_max) return error.VolumeLimit;
    var names: std.json.ObjectMap = .empty;
    for (rows) |row| {
        const labels = row.Labels orelse continue;
        if (labels != .object) return error.InvalidSnapshot;
        const owner = labels.object.get("com.docker.compose.project") orelse continue;
        if (owner != .string or !eq(u8, owner.string, project)) continue;
        const key = labels.object.get("com.docker.compose.volume") orelse continue;
        if (key != .string or key.string.len == 0 or generated(row.Name)) continue;
        if (!mounts.validName(row.Name)) return error.InvalidVolumeName;
        try names.put(arena, row.Name, .null);
    }
    return names;
}

fn declaredVolumes(arena: Allocator, project: std.json.ObjectMap, selection: *const @import("profiles.zig").Selection) !std.json.ObjectMap {
    const retained = if (selection.targets.count() == 0)
        std.json.ObjectMap.empty
    else
        try @import("resources.zig").retainedVolumes(arena, project, selection.all_services);
    var names: std.json.ObjectMap = .empty;
    for (project.get("services").?.object.values()) |service| {
        const list = service.object.get("volumes") orelse continue;
        for (list.array.items) |entry| {
            if (!eq(u8, entry.object.get("type").?.string, "volume")) continue;
            const key = entry.object.get("source") orelse continue;
            const volume = project.get("volumes").?.object.get(key.string).?;
            if (volume.object.contains("external") or volume.object.contains("driver_opts")) continue;
            const name = volume.object.get("name").?.string;
            if (!mounts.validName(name)) return error.InvalidVolumeName;
            if (!retained.contains(name)) try names.put(arena, name, .null);
        }
    }
    return names;
}

// Compose v5.8.1 pkg/compose/down.go and Engine v1.52 VolumeDelete.
// Without YAML a partial teardown can only associate a named volume with
// its consumer by inspecting the original container before removing it.
pub fn collect(arena: Allocator, engine: *Engine, project: std.json.ObjectMap, steps: []Step, selection: *const @import("profiles.zig").Selection, dry: bool, fileless: bool) ![]const Str {
    const partial = fileless and selection.targets.count() != 0;
    const candidates = if (fileless)
        try actualVolumes(arena, engine, project.get("name").?.string)
    else
        try declaredVolumes(arena, project, selection);
    var names = if (partial) std.json.ObjectMap.empty else candidates;
    // ContainerDelete(v) checks persisted anonymous labels and live
    // references atomically. Orphan removal never requests volume removal.
    for (steps) |*step| {
        if (step.action != .remove or step.cleanup != .service) continue;
        step.remove_anonymous = true;
        if (!dry and !partial) continue;
        const old = inspect(arena, engine, step.id.?) catch |err| {
            if (err == error.RequestRejected and engine.response.status == 404) continue;
            return err;
        };
        for (old.Mounts) |item| {
            if (!eq(u8, item.Type, "volume")) continue;
            if ((dry and generated(item.Name)) or (partial and candidates.contains(item.Name)))
                try names.put(arena, item.Name, .null);
        }
    }
    return names.keys();
}

// Compose 5.8.1 pkg/compose/down.go removeVolume. A configured name
// can refer to storage created by another project or outside Compose.
fn owned(arena: Allocator, engine: *Engine, route: Str, name: Str, project: Str) !bool {
    const body = engine.response.request(engine.path, "GET", route, 200) catch |err| {
        if (err == error.RequestRejected and engine.response.status == 404) return false;
        return err;
    };
    const Info = struct { Name: Str, Labels: ?std.json.Value = null };
    const info = try std.json.parseFromSliceLeaky(Info, arena, body, .{ .ignore_unknown_fields = true });
    if (!eq(u8, name, info.Name)) return error.InvalidSnapshot;
    const value = info.Labels orelse return false;
    if (value != .object) return error.InvalidSnapshot;
    const labels = value.object;
    if (generated(name)) return labels.contains("com.docker.volume.anonymous");
    const owner = labels.get("com.docker.compose.project") orelse return false;
    return owner == .string and eq(u8, owner.string, project);
}

pub fn removeVolumes(arena: Allocator, engine: *Engine, project: Str, names: []const Str, dry: bool, out: *std.Io.Writer) !void {
    for (names) |name| {
        var buf: ["/volumes/".len + mounts.name_max]u8 = undefined;
        const route = try std.fmt.bufPrint(&buf, "/volumes/{s}", .{name});
        if (!try owned(arena, engine, route, name, project)) continue;
        if (!dry) {
            std.debug.assert(!generated(name));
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
