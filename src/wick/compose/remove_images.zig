// Docker Compose v5.8.1 internal/images/prune.go, namedImages and
// unlabeledLocalImages. Wick's catalog tracks references, not Compose labels.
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

pub fn collect(arena: Allocator, project: std.json.ObjectMap, mode: Mode) ![]const Str {
    if (mode == .none) return &.{};
    const services = project.get("services").?.object;
    var names: std.json.ObjectMap = .empty;
    for (services.keys(), services.values()) |key, service| {
        if (service.object.contains("image")) {
            if (mode == .local) continue;
        }
        const ref = try Ref.parseName(try model.imageName(arena, project, key));
        var buffer: [name_max]u8 = undefined;
        const name = try ref.label(&buffer);
        if (!names.contains(name)) try names.put(arena, try arena.dupe(u8, name), .null);
    }
    return names.keys();
}

// Engine v1.52 ImageDelete. Never force removal: an occupied image base
// remains pinned by the engine, including containers outside this project.
pub fn apply(engine: *Engine, names: []const Str, dry: bool, out: *std.Io.Writer) !void {
    var failure: ?anyerror = null;
    for (names) |name| {
        remove(engine, name, dry, out) catch |err| {
            if (failure == null) failure = err;
        };
    }
    if (failure) |err| return err;
}

fn remove(engine: *Engine, name: Str, dry: bool, out: *std.Io.Writer) !void {
    if (!dry) {
        var buffer: ["/images/".len + name_max]u8 = undefined;
        const route = try std.fmt.bufPrint(&buffer, "/images/{s}", .{name});
        _ = engine.response.request(engine.path, "DELETE", route, 200) catch |err| {
            if (err != error.RequestRejected) return err;
            switch (engine.response.status) {
                404 => return,
                409 => return out.print("keep image {s} (in use)\n", .{name}),
                else => return err,
            }
        };
    }
    try out.print("remove image {s}\n", .{name});
}
