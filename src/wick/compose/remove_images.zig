// Docker Compose v5.8.1 internal/images/prune.go, namedImages and
// labeledLocalImages and unlabeledLocalImages.
const Scope = @import("image_scope.zig");
const std = @import("std");
const model = @import("model.zig");
const Ref = @import("../images/reference.zig").Ref;
const Engine = @import("execute.zig").Engine;
const Str = []const u8;
const Allocator = std.mem.Allocator;
// Ref.validate bounds both repository and selector to 96 bytes.
const name_max = 96 + 1 + 96;

pub const Mode = enum {
    none,
    local,
    all,

    pub fn parse(value: Str) !Mode {
        if (value.len == 0) return .none;
        if (std.mem.eql(u8, value, "local")) return .local;
        if (std.mem.eql(u8, value, "all")) return .all;
        return error.InvalidImageRemovalMode;
    }
};

pub fn collect(arena: Allocator, project: std.json.ObjectMap, mode: Mode, fileless: bool) ![]const Str {
    if (mode == .none) return &.{};
    const services = project.get("services").?.object;
    var names: std.json.ObjectMap = .empty;
    for (services.keys(), services.values()) |key, service| {
        if (service.object.contains("image")) {
            if (mode == .local) continue;
        } else if (fileless) continue; // Never invent tags from an incomplete snapshot.
        const ref = try Ref.parseName(try model.imageName(arena, project, key));
        var buffer: [name_max]u8 = undefined;
        const name = try ref.label(&buffer);
        if (!names.contains(name)) try names.put(arena, try arena.dupe(u8, name), .null);
    }
    return names.keys();
}

// Engine v1.52 ImageList groups aliases by manifest. Compose selects the
// first tag for each matching image and ignores untagged rows here.
pub const Removal = struct {
    names: []const Str = &.{},
    expected: std.StringHashMapUnmanaged(Str) = .empty,
};

pub fn tagged(a: Allocator, engine: *Engine, scope: Scope, names: []const Str) !Removal {
    try scope.validate();
    const query = try std.mem.concat(a, u8, &.{
        "/images/json?filters=%7B%22label%22%3A%7B%22com.docker.compose.project%3D",
        scope.project,
        "%22%3Atrue%7D%7D",
    });
    const bytes = try engine.response.request(engine.path, "GET", query, 200);
    const Row = struct { Id: Str, Labels: std.json.Value = .null, RepoTags: ?[]const Str = null };
    const rows = try std.json.parseFromSliceLeaky([]const Row, a, bytes, .{ .ignore_unknown_fields = true });
    if (rows.len > 512) return error.InvalidResponse;
    var unique: std.json.ObjectMap = .empty;
    var result: Removal = .{};
    for (names) |name| try unique.put(a, name, .null);
    for (rows) |row| {
        if (!scope.matches(row.Labels)) continue;
        const tags = row.RepoTags orelse continue;
        if (tags.len == 0) continue;
        const ref = try Ref.parseName(tags[0]);
        if (ref.pinned()) return error.InvalidResponse;
        var buffer: [name_max]u8 = undefined;
        const name = try ref.label(&buffer);
        if (unique.contains(name)) continue;
        const tag = try a.dupe(u8, name);
        _ = try @import("../images/reference.zig").key(row.Id);
        try result.expected.put(a, tag, try a.dupe(u8, row.Id));
        try unique.put(a, tag, .null);
    }
    result.names = unique.keys();
    return result;
}

pub fn dangling(a: Allocator, engine: *Engine, scope: Scope) !void {
    try scope.validate();
    const body = try std.json.Stringify.valueAlloc(a, scope, .{});
    const fd = try engine.response.open(engine.path, "POST", Scope.route, body, 200);
    defer _ = @import("c").close(fd);
    try engine.response.finish(fd);
}

// Engine v1.52 ImageDelete. Never force removal: an occupied image base
// remains pinned by the engine, including containers outside this project.
pub fn apply(engine: *Engine, images: Removal, dry: bool, out: *std.Io.Writer) !void {
    var failure: ?anyerror = null;
    for (images.names) |name| {
        remove(engine, name, images.expected.get(name), dry, out) catch |err| {
            if (failure == null) failure = err;
        };
    }
    if (failure) |err| return err;
}

fn remove(engine: *Engine, name: Str, expected: ?Str, dry: bool, out: *std.Io.Writer) !void {
    if (!dry) {
        var buffer: ["/images/".len + name_max + Scope.guard.len + 71]u8 = undefined;
        const route = try std.fmt.bufPrint(&buffer, "/images/{s}{s}{s}", .{ name, if (expected != null) Scope.guard else "", expected orelse "" });
        _ = engine.response.request(engine.path, "DELETE", route, 200) catch |err| {
            if (err != error.RequestRejected) return err;
            switch (engine.response.status) {
                404 => return,
                412 => return out.print("keep image {s} (tag changed)\n", .{name}),
                409 => return out.print("keep image {s} (in use)\n", .{name}),
                else => return err,
            }
        };
    }
    try out.print("remove image {s}\n", .{name});
}
