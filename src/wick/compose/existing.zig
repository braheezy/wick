// Compose v5.8.1 cmd/compose/compose.go and ps.go. With a named project
// but no file, select existing containers only. Never invent image,
// dependency, volume, or hook declarations from container names.
const std = @import("std");
const model = @import("model.zig");
const wire = @import("wire.zig");
const plan = @import("plan.zig");
const Selection = @import("profiles.zig").Selection;
const A = std.mem.Allocator;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Self = @This();

host: Str,
snapshot: ?wire.Snapshot = null,

pub fn load(self: *Self, a: A, env: std.process.Environ, op: plan.Command, name: Str, selection: *Selection) !std.json.Value {
    try model.validateProjectName(name);
    if (op == .start) selection.patterns = .exact;
    if (selection.patterns == .filter) selection.patterns = .labels;
    for (selection.targets.keys()) |target| {
        if (selection.patterns != .exact and std.mem.findAny(u8, target, "*?[\\") != null) continue;
        try model.validateServiceName(target);
    }
    if (env.getPosix("DOCKER_HOST") == null) self.host = try @import("../runtime/local.zig").manage(a, env, .start);
    var project: Map = .empty;
    try project.put(a, "name", .{ .string = name });
    var services: Map = .empty;
    if (op == .events) {
        // A future event may be the first container for the service.
        for (selection.targets.keys()) |target| try services.put(a, target, .{ .object = .empty });
    } else {
        const engine = try a.create(@import("execute.zig").Engine);
        try engine.init(self.host, env);
        self.snapshot = try engine.read(a, wire.route);
        services = try serviceMap(a, engine, self.snapshot.?, op, name);
    }
    // Label-based ps does not require targets to exist (cmd/compose/ps.go).
    if (op == .ps) for (selection.targets.keys()) |key| {
        if (std.mem.findAny(u8, key, "*?[\\") != null) continue;
        if (!services.contains(key)) try services.put(a, key, .{ .object = .empty });
        if (services.count() > model.services_max) return error.TooManyServices;
    };
    const selected = if (op == .down)
        try selectDown(a, selection, services)
    else
        try selection.select(a, services);
    try project.put(a, "services", .{ .object = selected });
    return .{ .object = project };
}

// Compose v5.8.1 pkg/compose/down.go ignores absent targets only when
// reconstructing a project. Never turn a disjoint selection into "all".
fn selectDown(a: A, selection: *Selection, services: Map) !Map {
    if (selection.targets.count() != 0) {
        var present: Map = .empty;
        for (selection.targets.keys()) |key| {
            if (services.contains(key)) try present.put(a, key, .null);
        }
        if (present.count() == 0) return .empty;
        selection.targets = present;
    }
    return selection.select(a, services);
}

// Also used after wait: the new snapshot can contain services outside
// the original selection, including newly created project containers.
pub fn serviceMap(a: A, engine: *@import("execute.zig").Engine, snapshot: wire.Snapshot, op: plan.Command, name: Str) !Map {
    var services: Map = .empty;
    var regular: std.StringArrayHashMapUnmanaged(wire.Container) = .empty;
    for (snapshot.containers) |record| {
        const owner = ownerFor(op, record) orelse continue;
        if (!std.mem.eql(u8, owner.project, name)) continue;
        const service = owner.one_off_service orelse owner.service;
        try services.put(a, service, .{ .object = .empty });
        if (services.count() > model.services_max) return error.TooManyServices;
        if (record.owner == null or owner.one_off_service != null) continue;
        const entry = try regular.getOrPut(a, service);
        if (!entry.found_existing or entry.value_ptr.owner.?.number > owner.number) entry.value_ptr.* = record;
    }
    switch (op) {
        .start, .stop, .restart, .down => for (regular.values()) |record| {
            // internal/projectloader/generate.go ServiceOfContainer.
            if (op == .down and record.image.len != 0)
                try services.getPtr(record.owner.?.service).?.object.put(a, "image", .{ .string = record.image });
            if (!record.has_dependencies) continue;
            var deps = inspectDependencies(a, engine, record) catch |err| {
                // Auto-removal may race teardown after the snapshot. The
                // remaining plan still addresses only the original IDs.
                if (op == .down and err == error.RequestRejected and engine.response.status == 404) continue;
                return err;
            };
            @import("dependency_label.zig").retainSelected(&deps, regular);
            if (deps.count() != 0) try services.getPtr(record.owner.?.service).?.object.put(a, "depends_on", .{ .object = deps });
        },
        else => {},
    }
    return services;
}

fn ownerFor(op: plan.Command, record: wire.Container) ?wire.Owner {
    // External Compose labels never authorize mutation or exec.
    return record.owner orelse switch (op) {
        .ps, .top, .port, .images => record.external,
        else => null,
    };
}

fn inspectDependencies(a: A, engine: *@import("execute.zig").Engine, record: wire.Container) !Map {
    const id = record.id;
    const Info = struct { Id: Str, Config: struct { Labels: struct { @"com.docker.compose.depends_on": Str } } };
    const route = try std.fmt.allocPrint(a, "/containers/{s}/json", .{id});
    const data = try engine.response.request(engine.path, "GET", route, 200);
    const info = try std.json.parseFromSliceLeaky(Info, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (!std.mem.eql(u8, info.Id, id)) return error.InvalidSnapshot;
    return @import("dependency_label.zig").decode(a, info.Config.Labels.@"com.docker.compose.depends_on", record.optional_dependencies);
}
