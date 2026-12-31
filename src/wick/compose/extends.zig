// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md,
// extends. Compose 5.8.1 resolves each document before merging -f layers.
const std = @import("std");
const parser = @import("parse.zig");
const merge = @import("merge.zig");
const model = @import("model.zig");
const Resolver = @This();
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Str = []const u8;
const Allocator = std.mem.Allocator;

vars: *@import("Variables.zig"),
budget: *parser.Budget,
remaining: usize,
resolve_paths: bool = true,
raw_config: bool = false,
list_variables: bool = false,
files: Map = .empty,
external_tags: parser.Tags = .empty,
active: [16]*Value = undefined,

const Document = struct {
    services: Map,
    directory: Str,
    tags: *parser.Tags,
};

pub fn mergeMode(self: *const Resolver) merge.Mode {
    if (self.list_variables) return .variables;
    if (self.raw_config) return .raw_config;
    return .normal;
}

pub fn apply(
    self: *Resolver,
    project: Map,
    directory: Str,
    diagnostic: *model.Diagnostic,
    tags: *parser.Tags,
) !void {
    const services = project.get("services") orelse return;
    if (services != .object) return error.ExpectedServices;
    if (services.object.count() > model.services_max) return error.TooManyServices;
    const doc = Document{ .services = services.object, .directory = directory, .tags = tags };
    for (doc.services.keys(), doc.services.values()) |name, *service| {
        if (service.* != .object or !service.object.contains("extends")) continue;
        diagnostic.* = .{ .service = name, .field = "extends" };
        try self.resolve(doc, service, 0, diagnostic);
        diagnostic.* = .{};
    }
}

// The services map never grows during traversal. Its stable value pointers
// identify active edges even across repeated references to an external file.
fn resolve(self: *Resolver, doc: Document, service: *Value, depth: usize, diagnostic: *model.Diagnostic) anyerror!void {
    if (service.* != .object) return error.ExpectedService;
    const spec = service.object.get("extends") orelse return;
    if (depth == self.active.len) return error.InheritanceTooDeep;
    for (self.active[0..depth]) |node| if (node == service) return error.InheritanceCycle;
    self.active[depth] = service;
    var name: ?Str = null;
    var file: ?Str = null;
    switch (spec) {
        .string => name = try text(spec),
        .object => |fields| for (fields.keys(), fields.values()) |key, value| {
            const field = std.meta.stringToEnum(@import("compose_fields").Extends, key) orelse
                return error.UnknownExtendsField;
            switch (field) {
                .service => name = try text(value),
                .file => file = try text(value),
            }
        },
        else => return error.InvalidExtends,
    }
    const key = name orelse return error.MissingExtendedService;
    const source = if (file) |path| try self.load(doc.directory, path) else doc;
    const parent = source.services.getPtr(key) orelse return error.UnknownExtendedService;
    try self.resolve(source, parent, depth + 1, diagnostic);
    var result = try parser.duplicate(self.vars.arena, self.budget, parent.*);
    if (file != null and !self.list_variables) {
        const directory = try @import("paths.zig").rebaseDirectory(
            self.vars.arena,
            doc.directory,
            source.directory,
            self.resolve_paths,
        );
        if (self.raw_config) {
            try @import("raw_config.zig").rebase(self.vars.arena, directory, result.object);
        } else {
            try rebase(self.vars.arena, directory, result.object);
        }
    }
    const removed = service.object.orderedRemove("extends");
    std.debug.assert(removed);
    try merge.inherit(self.vars.arena, &result.object, service.object, doc.tags, diagnostic, self.mergeMode());
    service.* = result;
}

fn text(value: Value) !Str {
    if (value != .string or value.string.len == 0) return error.InvalidExtends;
    return value.string;
}

fn load(self: *Resolver, directory: Str, file: Str) !Document {
    if (std.mem.eql(u8, file, "-") or std.mem.findAny(u8, file, ":\r\n\x00") != null)
        return error.InvalidExtendsFile;
    const arena = self.vars.arena;
    const path = try std.fs.path.resolveAlloc(arena, &.{ directory, file });
    errdefer std.debug.print("{f}: ", .{std.zig.fmtString(path)});
    const services = self.files.get(path) orelse blk: {
        if (self.files.count() == merge.files_max) return error.TooManyExtendedFiles;
        const bytes = @import("dotenv.zig").readText(arena, path, self.remaining) catch |err|
            return switch (err) {
                error.EnvFileTooLarge => error.ProjectTooLarge,
                error.InvalidEnvFile, error.OpenEnvFile => error.InvalidExtendsFile,
                error.EnvFileChanged => error.ProjectFileChanged,
                else => err,
            };
        self.remaining -= bytes.len;
        const root = try parser.parse(arena, bytes, self.budget, &self.external_tags);
        if (root != .object) return error.ExpectedProject;
        var entries = root.object.get("services") orelse return error.MissingServices;
        if (entries != .object) return error.ExpectedServices;
        if (entries.object.count() > model.services_max) return error.TooManyServices;
        if (!self.list_variables) try self.vars.transform(&entries, false);
        try self.files.putNoClobber(arena, path, entries);
        break :blk entries;
    };
    return .{
        .directory = std.fs.path.dirname(path) orelse ".",
        .services = services.object,
        .tags = &self.external_tags,
    };
}

// Rebase only the inherited fields. Child paths still belong to the caller.
// Deeper ancestors retain paths relative to the importing document when requested.
pub fn rebase(arena: Allocator, directory: Str, service: Map) !void {
    const local = @import("build_config.zig").local;
    if (service.get("develop")) |develop| {
        try @import("develop.zig").rebase(arena, directory, develop);
    }
    if (service.getPtr("build")) |build| {
        if (build.* == .string) {
            build.* = try local(arena, directory, build.*);
        } else if (build.* == .object) {
            if (build.object.getPtr("context")) |ctx| ctx.* = try local(arena, directory, ctx.*);
            if (build.object.getPtr("ssh")) |ssh| {
                ssh.* = try @import("ssh.zig").rebase(arena, directory, ssh.*);
            }
            if (build.object.getPtr("additional_contexts")) |more| {
                more.* = try model.environment(arena, more.*);
                for (more.object.values()) |*ctx| {
                    if (!std.mem.startsWith(u8, ctx.string, "service:"))
                        ctx.* = try local(arena, directory, ctx.*);
                }
            }
        }
    }
    for ([_]Str{ "env_file", "label_file" }) |field| {
        const files = service.getPtr(field) orelse continue;
        const entries = if (files.* == .array) files.array.items else @as([]Value, files[0..1]);
        for (entries) |*entry| {
            const path = if (entry.* == .object)
                entry.object.getPtr("path") orelse return error.InvalidEnvFile
            else
                entry;
            path.* = try local(arena, directory, path.*);
        }
    }
    const mounts = service.get("volumes") orelse return;
    if (mounts != .array) return error.ExpectedVolumes;
    for (mounts.array.items) |*item| {
        if (item.* == .string) {
            const src = std.mem.sliceTo(item.string, ':');
            if (!std.mem.startsWith(u8, src, ".")) continue;
            const path = try std.fs.path.resolveAlloc(arena, &.{ directory, src });
            if (std.fs.path.isAbsolute(path)) {
                item.string = try std.mem.concat(arena, u8, &.{ path, item.string[src.len..] });
            } else {
                item.* = try @import("resources.zig").rebaseShortBind(arena, item.string, path);
            }
        } else if (item.* == .object) {
            const kind = item.object.get("type") orelse return error.MissingMountField;
            if (!std.mem.eql(u8, try text(kind), "bind")) continue;
            const src = item.object.getPtr("source") orelse return error.MissingMountField;
            src.* = try local(arena, directory, src.*);
        }
    }
}

// Resolve a reverse-declared chain so every edge is active at once.
test "inheritance rejects cycles, unknown parents and excessive traversal" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    try t.expectError(error.InheritanceCycle, model.normalize(arena, "services: {a: {extends: b}, b: {extends: a}}", .{ .fallback = "demo" }));
    try t.expectError(error.UnknownExtendedService, model.normalize(arena, "services: {a: {extends: missing}}", .{ .fallback = "demo" }));
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(arena, "services:\n");
    for (0..17) |i| {
        try list.print(arena, "  s{d}: {{extends: s{d}}}\n", .{ i, i + 1 });
    }
    try list.appendSlice(arena, "  s17: {image: alpine}\n");
    try t.expectError(error.InheritanceTooDeep, model.normalize(arena, list.items, .{
        .fallback = "demo",
    }));
}
