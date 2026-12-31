// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 15-profiles.md.
// Docker Compose 5.8.1 global --profile, up --no-deps and build --with-dependencies.
const std = @import("std");
const config = @import("build_config.zig");
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const Selection = struct {
    enabled: Map = .empty,
    declared: Map = .empty,
    targets: Map = .empty,
    runtime: Map = .empty,
    // Borrow the merged service keys before profile and target selection.
    all_services: Map = .empty,
    mode: enum { config, config_target, startup, build, pull, lifecycle } = .config,
    dependencies: bool = true,
    restart_dependents: bool = false,
    down_dependents: bool = false,
    patterns: enum { exact, expand, filter, labels, literal } = .exact,
    start_dependencies: bool = false,

    pub fn needsBuildGraph(self: *const Selection) bool {
        return self.mode != .lifecycle and self.mode != .pull;
    }

    pub fn environment(self: *Selection, arena: Allocator, raw: Str) !void {
        if (self.enabled.count() != 0) return;
        var names = std.mem.splitScalar(u8, raw, ',');
        while (names.next()) |name| {
            // compose-go v2.17.0 cli/options.go WithDefaultProfiles
            // retains empty elements, including the unset default.
            const trim = @import("dotenv.zig").trimWhitespace;
            const key = try trim(try trim(name, true), false);
            try self.enabled.put(arena, key, .null);
        }
    }

    pub fn register(self: *Selection, arena: Allocator, service: *Map) !void {
        const profiles = service.getPtr("profiles") orelse return;
        if (profiles.* != .array) return error.ExpectedProfiles;
        var unique: Map = .empty;
        for (profiles.array.items) |item| {
            if (item != .string) return error.ExpectedProfileName;
            try unique.put(arena, item.string, .null);
            try self.declared.put(arena, item.string, .null);
        }
        if (unique.count() == 0) {
            _ = service.orderedRemove("profiles");
            return;
        }
        profiles.array.items.len = unique.count();
        for (profiles.array.items, unique.keys()) |*item, name| item.* = .{ .string = name };
    }

    pub fn active(self: *const Selection, service: Map) bool {
        const profiles = service.get("profiles") orelse return true;
        if (self.enabled.contains("*")) return true;
        for (profiles.array.items) |item| if (self.enabled.contains(item.string)) return true;
        return false;
    }

    // The ordered set doubles as a bounded work queue. Each service enters once.
    fn expand(self: *const Selection, arena: Allocator, all: Map, set: *Map, builds: bool) !void {
        var i: usize = 0;
        while (i < set.count()) : (i += 1) {
            std.debug.assert(set.count() <= all.count());
            const service = all.get(set.keys()[i]).?.object;
            if (self.dependencies and (!builds or self.mode == .build)) {
                if (service.get("depends_on")) |deps| {
                    for (deps.object.keys(), deps.object.values()) |key, edge| {
                        const dep = all.get(key) orelse return error.UndefinedDependency;
                        if (!self.active(dep.object)) {
                            if (!edge.object.get("required").?.bool) continue;
                            return error.DisabledDependency;
                        }
                        try set.put(arena, key, .null);
                    }
                }
            }
            if (!builds) continue;
            for (config.contexts(service).values()) |ctx| {
                const key = config.dependency(ctx) orelse continue;
                const dep = all.get(key) orelse return error.UnknownBuildService;
                if (!self.active(dep.object)) return error.DisabledDependency;
                try set.put(arena, key, .null);
            }
        }
    }

    // Compose 5.8.1 internal/depgraph.WithRootNodesAndDown includes every
    // active dependent. Restart only follows explicitly restartable edges.
    fn dependents(self: *const Selection, arena: Allocator, all: Map, included: *Map) !void {
        for (0..all.count()) |_| {
            const before = included.count();
            for (all.keys(), all.values()) |key, service| {
                if (included.contains(key) or !self.active(service.object)) continue;
                const deps = service.object.get("depends_on") orelse continue;
                for (deps.object.keys(), deps.object.values()) |dep, edge| {
                    if (!included.contains(dep)) continue;
                    if (!self.down_dependents and !edge.object.contains("restart")) continue;
                    try included.put(arena, key, .null);
                    break;
                }
            }
            if (included.count() == before) return;
        }
    }

    // compose-go v2.17.0 types/project.go WithServicesEnabled enables
    // profiles of disabled exact targets after project consistency checks.
    fn enableTargets(self: *Selection, arena: Allocator, all: Map) !void {
        var extra: Map = .empty;
        for (self.targets.keys()) |name| {
            const service = all.get(name) orelse continue;
            if (self.active(service.object)) continue;
            const profiles = service.object.get("profiles").?;
            for (profiles.array.items) |item| try extra.put(arena, item.string, .null);
        }
        for (extra.keys()) |profile| try self.enabled.put(arena, profile, .null);
    }

    fn expandPatterns(self: *Selection, arena: Allocator, all: Map) !void {
        if (self.targets.count() == 0) return;
        switch (self.mode) {
            .config_target, .build, .pull => {},
            else => if (self.patterns != .expand and self.patterns != .filter) return,
        }
        var active_services: Map = .empty;
        for (all.keys(), all.values()) |key, service| {
            if (self.active(service.object)) try active_services.put(arena, key, .null);
        }
        var selected: Map = .empty;
        var budget = @import("service_pattern.zig"){};
        for (self.targets.keys()) |pattern| try budget.add(arena, &selected, active_services, pattern);
        // Compose v5.8.1 pkg/compose/containers.go filters by literal
        // service labels even after project selection validates patterns.
        if (self.patterns != .filter) self.targets = selected;
    }

    // Compose v5.8.1 loads selected services with dependencies before
    // up/run apply IgnoreDependencies or pull/build trim their targets.
    fn checkTargetDependencies(self: *const Selection, arena: Allocator, all: Map, included: Map) !void {
        if (self.dependencies or self.targets.count() == 0) return;
        if (self.mode != .startup and self.mode != .build and self.mode != .pull) return;
        var validating = self.*;
        validating.dependencies = true;
        var reachable = try included.clone(arena);
        try validating.expand(arena, all, &reachable, false);
    }

    pub fn select(self: *Selection, arena: Allocator, all: Map) !Map {
        self.all_services = all;
        try self.enableTargets(arena, all);
        try self.expandPatterns(arena, all);
        if (self.patterns == .exact or self.patterns == .labels) {
            for (self.targets.keys()) |key| {
                if (self.patterns == .labels and std.mem.findAny(u8, key, "*?[\\") != null) continue;
                if (!all.contains(key)) return error.UnknownService;
            }
        }
        var included: Map = .empty;
        for (all.keys(), all.values()) |key, service| {
            if (self.targets.count() != 0 and !self.targets.contains(key)) continue;
            if (self.active(service.object)) try included.put(arena, key, .null);
        }
        if (self.mode == .startup and included.count() == 0) return error.NoServiceSelected;
        try self.checkTargetDependencies(arena, all, included);
        if (self.start_dependencies or self.mode == .startup or self.mode == .pull or self.mode == .config_target) {
            try self.expand(arena, all, &included, false);
        }
        if (self.down_dependents or (self.restart_dependents and self.dependencies)) try self.dependents(arena, all, &included);
        for (included.keys()) |key| try self.runtime.put(arena, key, .null);
        if (self.mode == .startup or self.mode == .build) try self.expand(arena, all, &included, true);

        // Preserve file order for stable image queries and Bake target indices.
        var result: Map = .empty;
        for (all.keys(), all.values()) |key, value| {
            if (!included.contains(key)) continue;
            var service = value.object;
            if (self.mode == .lifecycle or (self.mode == .startup and self.dependencies and self.runtime.contains(key))) {
                try restrictEdges(arena, &service, included);
            } else if (!self.dependencies or (self.mode == .startup and !self.runtime.contains(key))) {
                _ = service.orderedRemove("depends_on");
            }
            try result.put(arena, key, .{ .object = service });
        }
        return result;
    }

    // Build-only inputs must never enter the image query or consume VM slots.
    pub fn runtimeProject(self: *const Selection, arena: Allocator, project: Map) !Map {
        const services = project.get("services").?.object;
        if (self.runtime.count() == services.count()) return project;
        var result: Map = .empty;
        for (project.keys(), project.values()) |key, value| try result.put(arena, key, value);
        var runtime: Map = .empty;
        for (services.keys(), services.values()) |key, service| {
            if (self.runtime.contains(key)) try runtime.put(arena, key, service);
        }
        result.getPtr("services").?.* = .{ .object = runtime };
        return result;
    }
};

// Keep reverse teardown ordering only between services in this invocation.
fn restrictEdges(arena: Allocator, service: *Map, included: Map) !void {
    const deps = service.fetchOrderedRemove("depends_on") orelse return;
    var edges: Map = .empty;
    for (deps.value.object.keys(), deps.value.object.values()) |dep, condition| {
        if (included.contains(dep)) try edges.put(arena, dep, condition);
    }
    if (edges.count() != 0) try service.put(arena, "depends_on", .{ .object = edges });
}
