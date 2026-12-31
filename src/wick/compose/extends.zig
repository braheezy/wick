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
display_paths: bool = false,
raw_config: bool = false,
list_variables: bool = false,
files: Map = .empty,
publication_files: ?*Map = null,
section: Str = "services",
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
    defer self.section = "services";
    for ([_]Str{ "services", "jobs" }) |section| {
        self.section = section;
        const entries = project.get(section) orelse continue;
        try self.applySection(entries, directory, diagnostic, tags);
    }
}

fn applySection(self: *Resolver, services: Value, directory: Str, diagnostic: *model.Diagnostic, tags: *parser.Tags) !void {
    if (services != .object) return error.ExpectedServices;
    if (services.object.count() > model.services_max) return error.TooManyServices;
    const doc = Document{ .services = services.object, .directory = directory, .tags = tags };
    for (doc.services.keys(), doc.services.values()) |name, *service| {
        if (service.* != .object or !service.object.contains("extends")) continue;
        diagnostic.* = .{ .job = std.mem.eql(u8, self.section, "jobs"), .service = name, .field = "extends" };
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
        try self.rebaseService(directory, result.object);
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
    if (self.publication_files != null and std.mem.indexOfAny(u8, file, "/$") != null) return error.InvalidExtendsFile;
    errdefer std.debug.print("{f}: ", .{std.zig.fmtString(path)});
    const cache_key = try std.fmt.allocPrint(arena, "{s}:{s}", .{ self.section, path });
    const services = self.files.get(cache_key) orelse blk: {
        if (self.files.count() == merge.files_max) return error.TooManyExtendedFiles;
        const bytes = @import("dotenv.zig").readFile(arena, path, self.remaining, self.publication_files == null) catch |err|
            return switch (err) {
                error.EnvFileTooLarge => error.ProjectTooLarge,
                error.InvalidEnvFile, error.OpenEnvFile => error.InvalidExtendsFile,
                error.EnvFileChanged => error.ProjectFileChanged,
                else => err,
            };
        self.remaining -= bytes.len;
        // Publish the exact unexpanded source used to resolve this service.
        // Never re-open a project-controlled path during artifact assembly.
        if (self.publication_files) |files| {
            if (files.get(file)) |previous| {
                if (!std.mem.eql(u8, previous.string, bytes)) return error.ProjectFileChanged;
            } else try files.put(arena, file, .{ .string = bytes });
        }
        var root: Map = .empty;
        var location: model.Diagnostic = .{};
        for (try parser.documents(arena, bytes, self.budget)) |*doc| {
            if (doc.root != .object) return error.ExpectedProject;
            const section = doc.root.object.getPtr(self.section) orelse continue;
            if (section.* != .object) return error.ExpectedServices;
            if (!self.list_variables) try self.vars.transform(section, false);
            try merge.apply(arena, &root, doc.root.object, &doc.tags, &location, self.mergeMode());
        }
        const entries = root.get(self.section) orelse return error.MissingServices;
        if (entries != .object) return error.ExpectedServices;
        if (entries.object.count() > model.services_max) return error.TooManyServices;
        try self.files.putNoClobber(arena, cache_key, entries);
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
pub fn rebaseService(self: *const Resolver, directory: Str, service: Map) !void {
    const arena = self.vars.arena;
    const contextPath = @import("build_config.zig").contextPath;
    if (service.get("develop")) |develop| {
        const base = if (self.display_paths) self.vars.paths(directory) else @as(@import("paths.zig").Base, .{ .directory = directory });
        try @import("develop.zig").rebase(arena, base, develop, self.display_paths);
    }
    if (self.raw_config) return @import("raw_config.zig").rebase(arena, directory, service);
    if (service.getPtr("build")) |build| {
        if (build.* == .string) {
            build.* = try contextPath(arena, .{ .directory = directory }, build.*, false);
        } else if (build.* == .object) {
            if (build.object.getPtr("context")) |ctx| ctx.* = try contextPath(arena, .{ .directory = directory }, ctx.*, false);
            if (build.object.getPtr("ssh")) |ssh| {
                ssh.* = try @import("ssh.zig").rebase(arena, directory, ssh.*);
            }
            if (build.object.getPtr("additional_contexts")) |more| {
                more.* = try @import("build_config.zig").contextMap(arena, more.*, false);
                for (more.object.values()) |*ctx| {
                    if (ctx.string.len == 0) continue;
                    ctx.* = try contextPath(arena, .{ .directory = directory }, ctx.*, true);
                }
            }
        }
    }
    try rebaseHooks(arena, directory, service, false);
    try containerPaths(arena, directory, service);
}

// compose-go v2.17.0 paths/resolve.go services.*.pre_start.*.
// Resolve explicit hook paths before merging child fields or parent defaults.
pub fn rebaseHooks(arena: Allocator, directory: Str, service: Map, raw: bool) !void {
    const hooks = service.get("pre_start") orelse return;
    if (hooks != .array or hooks.array.items.len > 16) return error.InvalidPreStart;
    for (hooks.array.items) |hook| {
        if (hook != .object) return error.InvalidPreStart;
        if (raw) {
            try @import("raw_config.zig").containerPaths(arena, directory, hook.object);
        } else {
            try containerPaths(arena, directory, hook.object);
        }
    }
}

fn containerPaths(arena: Allocator, directory: Str, service: Map) !void {
    const local = @import("build_config.zig").local;
    for ([_]Str{ "env_file", "label_file" }) |field| {
        const files = service.getPtr(field) orelse continue;
        const entries = if (files.* == .array) files.array.items else @as([]Value, files[0..1]);
        for (entries) |*entry| {
            const path = if (entry.* == .object)
                entry.object.getPtr("path") orelse return error.InvalidEnvFile
            else
                entry;
            path.* = try local(arena, .{ .directory = directory }, path.*);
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
            src.* = try local(arena, .{ .directory = directory }, src.*);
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
