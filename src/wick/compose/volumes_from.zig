// Compose spec 2109aa20 05-services.md volumes_from and compose-go
// v2.17.0 loader/normalize.go. Expand service mounts from the model.
// Explicit containers are pinned to native records in the same project.
const std = @import("std");
const model = @import("model.zig");
const Map = std.json.ObjectMap;
const V = std.json.Value;
const Str = []const u8;
const A = std.mem.Allocator;
const eq = std.mem.eql;
const limit = @import("../container/mount.zig").limit;

const wire = @import("wire.zig");

const Reference = struct {
    container: bool = false,
    later: usize = 0,
    name: Str,
    ro: bool,

    fn parse(item: V) !Reference {
        if (item != .string) return error.InvalidVolumesFrom;
        var parts = std.mem.splitScalar(u8, item.string, ':');
        const first = parts.next().?;
        const container = eq(u8, first, "container") and std.mem.startsWith(u8, item.string, "container:");
        const name = if (container) parts.next() orelse return error.InvalidVolumesFrom else first;
        if (container and !wire.reservedName(name)) try wire.validateContainerName(name);
        const mode = parts.next() orelse "rw";
        if (name.len == 0 or parts.next() != null) return error.InvalidVolumesFrom;
        if (!eq(u8, mode, "rw") and !eq(u8, mode, "ro")) return error.InvalidVolumesFrom;
        return .{ .container = container, .name = name, .ro = eq(u8, mode, "ro") };
    }
};

// Engine API v1.52 HostConfig.VolumesFrom. Resolve only native project
// records and pin a full ID. Stopped providers retain their mounts.
fn resolve(snapshot: wire.Snapshot, project: Str, name: Str) !Str {
    var found: ?wire.Container = null;
    for (snapshot.containers) |item| {
        const matches = if (wire.reservedName(name)) std.mem.startsWith(u8, item.id, name) else eq(u8, item.name, name);
        if (!matches) continue;
        if (found != null) return error.AmbiguousVolumeProvider;
        found = item;
    }
    const record = found orelse return error.MissingVolumeProvider;
    const owner = record.owner orelse return error.MissingVolumeProvider;
    if (!eq(u8, project, owner.project) or owner.one_off_service != null) return error.MissingVolumeProvider;
    return record.id;
}

pub fn pinned(a: A, service: Map, project: Str, snapshot: wire.Snapshot) ![]const Str {
    const refs = service.get("volumes_from") orelse return &.{};
    var result: std.ArrayList(Str) = .empty;
    for (refs.array.items) |item| {
        const ref = try Reference.parse(item);
        if (!ref.container) continue;
        if (!snapshot.container_volumes) return error.UnsupportedVolumesFrom;
        const id = try resolve(snapshot, project, ref.name);
        const spec = try std.fmt.allocPrint(a, "{s}:{s}", .{ id, if (ref.ro) "ro" else "rw" });
        try result.append(a, spec);
    }
    return result.items;
}

// compose-go v2.17.0 loader/normalize.go addVolumesFromDependencies.
// Config keeps the full reference even when the guest cannot mount it.
pub fn dependency(text: Str) ?Str {
    if (std.mem.startsWith(u8, text, "container:")) return null;
    return std.mem.sliceTo(text, ':');
}

pub fn dependencies(a: A, service: *Map, list: V, behavior: model.LoadBehavior) !void {
    if (list != .array or list.array.items.len > model.services_max) return error.InvalidVolumesFrom;
    for (list.array.items) |item| {
        if (item != .string) return error.InvalidVolumesFrom;
        if (behavior.launch) _ = try Reference.parse(item);
        const peer = dependency(item.string) orelse continue;
        if (behavior.normalize_defaults) try model.implicitDependency(a, service, peer, false);
    }
}

pub fn expand(a: A, services: Map, runtime: Map, diagnostic: *model.Diagnostic) !void {
    const indices = try model.order(services);
    for (indices[0..services.count()]) |index| {
        const key = services.keys()[index];
        if (!runtime.contains(key)) continue;
        const service = &services.values()[index].object;
        const refs = service.get("volumes_from") orelse continue;
        diagnostic.* = .{ .service = key, .field = "volumes_from" };
        try inheritOrdered(a, service, services, refs.array.items, runtime, diagnostic, 0);
        try flatten(a, service, services, null);
        diagnostic.* = .{};
    }
}

// Moby v28.5.1 daemon/volumes.go registerMountPoints, steps 2-3.
// Later providers replace earlier providers. Local mounts always win.
// A provider can itself mix declared mounts and live container sources.
const later_key = "\x00later_containers";

pub fn laterContainers(mount: Map) usize {
    return if (mount.get(later_key)) |count| @intCast(count.integer) else 0;
}

fn containerCount(service: Map) !usize {
    const refs = service.get("volumes_from") orelse return 0;
    var count: usize = 0;
    for (refs.array.items) |item| {
        if ((try Reference.parse(item)).container) count += 1;
    }
    return count;
}

// Image defaults sit below every live source at the same destination.
pub fn imageDefault(a: A, service: Map, mount: *Map) !void {
    const count = try containerCount(service);
    if (count != 0) try mount.put(a, later_key, .{ .integer = @intCast(count) });
}

// The launch model already contains flattened container references.
// Revisit only destinations introduced by the provider image.
pub fn imageProviders(a: A, services: Map, service: *Map) !void {
    const refs = service.get("volumes_from") orelse return;
    var later: usize = 0;
    var index = refs.array.items.len;
    while (index > 0) {
        index -= 1;
        var ref = try Reference.parse(refs.array.items[index]);
        if (ref.container) {
            later += 1;
            continue;
        }
        const source = services.get(ref.name) orelse return error.UndefinedDependency;
        ref.later = later -| try containerCount(source.object);
        try inheritProvider(a, service, source.object, ref);
    }
}

fn inheritOrdered(a: A, service: *Map, services: Map, entries: []const V, runtime: ?Map, diagnostic: ?*model.Diagnostic, trailing: usize) !void {
    var index = entries.len;
    var later = trailing;
    while (index > 0) {
        index -= 1;
        if (diagnostic) |d| d.index = index;
        var ref = try Reference.parse(entries[index]);
        if (ref.container) {
            later += 1;
            continue;
        }
        if (runtime) |selected| {
            if (!selected.contains(ref.name)) return error.UndefinedDependency;
            const deps = service.get("depends_on") orelse return error.UndefinedDependency;
            if (!deps.object.contains(ref.name)) return error.UndefinedDependency;
        }
        const source = services.get(ref.name) orelse return error.UndefinedDependency;
        ref.later = later;
        try inheritProvider(a, service, source.object, ref);
        later += try containerCount(source.object);
        if (later > model.services_max) return error.InvalidVolumesFrom;
    }
}

// The project is already in dependency order. Forward existing-container
// references through service chains without adding dependencies or
// widening a read-only edge. Limit expansion even for diamond graphs.
fn appendContainers(a: A, list: *std.json.Array, source: Map, ro: bool) !void {
    const refs = source.get("volumes_from") orelse return;
    for (refs.array.items) |item| {
        const ref = try Reference.parse(item);
        if (!ref.container) continue;
        if (list.items.len >= model.services_max) return error.InvalidVolumesFrom;
        const spec = if (ro and !ref.ro) try std.fmt.allocPrint(a, "container:{s}:ro", .{ref.name}) else item.string;
        try list.append(.{ .string = spec });
    }
}

fn flatten(a: A, service: *Map, services: Map, parent: ?Str) !void {
    var list = std.json.Array.init(a);
    const entries = if (service.get("volumes_from")) |refs| refs.array.items else &.{};
    for (entries) |item| {
        if (list.items.len >= model.services_max) return error.InvalidVolumesFrom;
        try list.append(item);
        const ref = try Reference.parse(item);
        if (!ref.container) try appendContainers(a, &list, services.get(ref.name).?.object, ref.ro);
    }
    if (parent) |key| try appendContainers(a, &list, services.get(key).?.object, false);
    if (list.items.len > entries.len) try service.put(a, "volumes_from", .{ .array = list });
}

fn inheritProvider(a: A, service: *Map, source: Map, ref: Reference) !void {
    // Runtime secrets, inline configs and tmpfs are separate from volumes.
    // File configs have already become binds. Keep those grants local too.
    const mounts = source.get("volumes") orelse return;
    for (mounts.array.items) |mount| {
        if (configTarget(source, mount.object.get("target").?.string)) continue;
        try inherit(a, service, mount.object, ref);
    }
}

pub fn configTarget(source: Map, target: Str) bool {
    const grants = source.get("configs") orelse return false;
    for (grants.array.items) |grant| {
        if (grant.object.get("target")) |path| {
            if (eq(u8, target, std.mem.trimEnd(u8, path.string, "/"))) return true;
        } else if (target.len > 0 and target[0] == '/' and eq(u8, target[1..], grant.object.get("source").?.string)) return true;
    }
    return false;
}

// Compose v5.8.1 pkg/compose/pre_start.go appends the parent after
// explicit volumes_from. Keep the normalized hook immutable across replicas.
pub fn inheritHook(a: A, service: *Map, services: Map, key: Str) !void {
    if (service.getPtr("volumes")) |items| {
        var copy = std.json.Array.init(a);
        try copy.appendSlice(items.array.items);
        items.* = .{ .array = copy };
    }
    const parent = services.get(key).?.object;
    if (parent.get("volumes")) |list| {
        for (list.array.items) |mount| {
            if (eq(u8, mount.object.get("type").?.string, "tmpfs")) continue;
            try inherit(a, service, mount.object, .{ .name = key, .ro = false });
        }
    }
    if (service.get("volumes_from")) |refs| {
        try inheritOrdered(a, service, services, refs.array.items, null, null, try containerCount(parent));
    }
    try flatten(a, service, services, key);
}

// Check after CLI scale overrides, including providers with only named
// mounts or binds. A service declaration alone is not a live source.
pub fn validateProviders(service: Map, providers: Map) !void {
    const refs = service.get("volumes_from") orelse return;
    for (refs.array.items) |item| {
        const ref = try Reference.parse(item);
        if (ref.container) continue;
        const source = providers.get(ref.name) orelse return error.UndefinedDependency;
        if (@import("replicas.zig").count(source.object) == 0) return error.MissingVolumeProvider;
    }
}

pub fn checkHookProviders(service: Map, project: Str, containers: []const @import("wire.zig").Container) !void {
    const refs = service.get("volumes_from") orelse return;
    for (refs.array.items) |item| {
        const ref = try Reference.parse(item);
        if (ref.container) continue;
        for (containers) |record| {
            const owner = record.owner orelse continue;
            if (owner.one_off_service != null or owner.number != 1) continue;
            if (eq(u8, project, owner.project) and eq(u8, ref.name, owner.service)) break;
        } else return error.MissingVolumeProvider;
    }
}

fn inherit(a: A, service: *Map, mount: Map, ref: Reference) !void {
    const target = mount.get("target").?.string;
    const slot = try service.getOrPut(a, "volumes");
    if (!slot.found_existing) slot.value_ptr.* = .{ .array = std.json.Array.init(a) };
    const mounts = &slot.value_ptr.array;
    // Explicit mounts and later providers have already claimed their targets.
    for (mounts.items) |existing| {
        if (eq(u8, existing.object.get("target").?.string, target)) return;
    }
    if (mounts.items.len >= limit) return error.TooManyMounts;
    if (@import("memory_mounts.zig").conflicts(service.*, target))
        return error.ConflictingMounts;
    // A consumer can narrow access without modifying a sibling's mount.
    var copy: Map = .empty;
    for (mount.keys(), mount.values()) |k, v| try copy.put(a, k, v);
    const later = ref.later + laterContainers(mount);
    if (later > model.services_max) return error.InvalidVolumesFrom;
    if (later != 0) try copy.put(a, later_key, .{ .integer = @intCast(later) });
    if (!mount.contains("source") and !copy.contains(origin_key))
        try copy.put(a, origin_key, .{ .string = ref.name });
    if (ref.ro) try copy.put(a, "read_only", .{ .bool = true });
    try mounts.append(.{ .object = copy });
}

// This key exists only on expanded mounts, after validation and before the
// Engine request is encoded. Keep the original producer through chains.
const origin_key = "\x00volume_owner";

pub const Origin = struct {
    producer: Str,
    target: Str,
};

pub fn origins(a: A, service: Map, hash: *std.crypto.hash.sha2.Sha256) ![]const Origin {
    const list = service.get("volumes") orelse return &.{};
    var result: std.ArrayList(Origin) = .empty;
    for (list.array.items) |mount| {
        const origin = mount.object.get(origin_key) orelse continue;
        const target = mount.object.get("target").?.string;
        hash.update("\x00volumes_from\x00");
        hash.update(origin.string);
        hash.update("\x00");
        hash.update(target);
        try result.append(a, .{ .producer = origin.string, .target = target });
    }
    return result.items;
}

pub fn changed(list: []const Origin, services: Map, first_created: []const bool, hook_providers: ?Map) !bool {
    var result = false;
    for (list) |item| {
        // A hook plan contains only the runner. Its sibling providers
        // already exist, so there is no pending replacement to propagate.
        const index = services.getIndex(item.producer) orelse {
            const providers = hook_providers orelse return error.UndefinedDependency;
            const source = providers.get(item.producer) orelse return error.UndefinedDependency;
            if (@import("replicas.zig").count(source.object) == 0) return error.MissingVolumeProvider;
            continue;
        };
        if (@import("replicas.zig").count(services.values()[index].object) == 0)
            return error.MissingVolumeProvider;
        if (first_created[index]) result = true;
    }
    return result;
}

test "volume consumers require a selected producer after scale overrides" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const services = (try std.json.parseFromSliceLeaky(V, a,
        \\{"db":{"scale":2},"web":{"volumes_from":["db:ro"]}}
    , .{})).object;
    const web = services.get("web").?.object;
    try validateProviders(web, services);
    const origins_list = [_]Origin{.{ .producer = "db", .target = "/cache" }};
    try t.expect(!try changed(&origins_list, services, &.{ false, false }, null));
    try t.expect(try changed(&origins_list, services, &.{ true, false }, null));
    var scales: @import("replicas.zig").Overrides = .{};
    try scales.set(a, "db=0");
    try scales.apply(a, services);
    try t.expectError(error.MissingVolumeProvider, validateProviders(web, services));
}

test "later providers win while explicit mounts and hook parent mounts retain priority" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try model.normalize(a,
        \\services:
        \\  left: {image: alpine, volumes: [left:/shared]}
        \\  right: {image: alpine, volumes: [right:/shared]}
        \\  mixed: {image: alpine, volumes_from: [left, right:ro, container:db]}
        \\  chain: {image: alpine, volumes_from: [mixed, container:cache]}
        \\  last: {image: alpine, volumes_from: [container:db, right, left]}
        \\  local: {image: alpine, volumes_from: [mixed, right], volumes: [local:/shared]}
        \\volumes: {left: {}, right: {}, local: {}}
    , .{ .fallback = "demo", .scope = .launch });
    const services = project.object.get("services").?.object;
    for ([_]struct { Str, Str, usize, bool }{
        .{ "mixed", "right", 1, true },
        .{ "chain", "right", 2, true },
        .{ "last", "left", 0, false },
        .{ "local", "local", 0, false },
    }) |case| {
        const mounts = services.get(case[0]).?.object.get("volumes").?.array.items;
        try t.expectEqual(1, mounts.len);
        try t.expectEqualStrings(case[1], mounts[0].object.get("source").?.string);
        try t.expectEqual(case[2], laterContainers(mounts[0].object));
        try t.expectEqual(case[3], mounts[0].object.contains("read_only"));
    }
    var hook = (try std.json.parseFromSliceLeaky(V, a,
        \\{"volumes_from":["right:ro","container:db"]}
    , .{})).object;
    try inheritHook(a, &hook, services, "left");
    const target = hook.get("volumes").?.array.items[0].object;
    try t.expectEqualStrings("left", target.get("source").?.string);
    try t.expectEqual(0, laterContainers(target));
}
