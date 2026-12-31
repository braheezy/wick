// compose-spec 2109aa20513b6aa60c40c994b7b1496911734187, 14-include.md.
// Docker Compose 5.8.1 loads each path group with a local project directory.
// Only the final application selects profiles and validates dependencies.
const std = @import("std");
const parser = @import("parse.zig");
const merge = @import("merge.zig");
const Resolver = @import("extends.zig");
const dotenv = @import("dotenv.zig");
const Loader = @This();
const Str = []const u8;
const Map = std.json.ObjectMap;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

diagnostic: *@import("model.zig").Diagnostic,
active: [merge.files_max]Str = undefined,
defaults: [merge.files_max]Map = undefined,
count: usize = 0,
remaining: usize = merge.files_max,

pub fn mergeDocument(self: *Loader, resolver: *Resolver, doc: *parser.Document, directory: Str, project: *Map) anyerror!void {
    if (doc.root != .object) return error.ExpectedProject;
    const layer = try self.expand(resolver, doc.root.object, directory, &doc.tags);
    if (project.count() == 0 and doc.tags.count() == 0) {
        project.* = layer;
    } else try merge.apply(resolver.vars.arena, project, layer, &doc.tags, self.diagnostic, resolver.mergeMode());
    if (!resolver.list_variables) try merge.validateLayer(project.*, self.diagnostic);
}

pub fn expand(
    self: *Loader,
    resolver: *Resolver,
    doc: Map,
    directory: Str,
    tags: *parser.Tags,
) anyerror!Map {
    const vars = resolver.vars;
    if (!resolver.list_variables) {
        for (doc.keys(), doc.values()) |key, *value| {
            if (!std.mem.eql(u8, key, "name")) try vars.transform(value, false);
        }
    }
    try resolver.apply(doc, directory, self.diagnostic, tags);
    var project = doc;
    const includes = project.get("include") orelse return project;
    self.diagnostic.field = "include";
    if (includes != .array) return error.ExpectedIncludes;
    _ = project.orderedRemove("include");
    // The parent wins over the first include, then the second, and so on.
    for (includes.array.items) |item| {
        const spec = try Spec.parse(vars.arena, directory, item);
        var base = try self.load(resolver, spec, directory);
        try merge.apply(vars.arena, &base, project, tags, self.diagnostic, resolver.mergeMode());
        project = base;
    }
    self.diagnostic.* = .{};
    return project;
}

const Spec = struct {
    paths: []const Str = &.{},
    env: []const Str = &.{},
    directory: Str = "",
    absolute_directory: bool = false,

    fn parse(arena: Allocator, parent: Str, item: Value) !Spec {
        var spec = Spec{};
        switch (item) {
            .string => spec.paths = try pathsFor(arena, parent, item),
            .object => |fields| for (fields.keys(), fields.values()) |key, value| {
                const field = std.meta.stringToEnum(@import("compose_fields").Include, key) orelse
                    return error.UnknownIncludeField;
                switch (field) {
                    .path => spec.paths = try pathsFor(arena, parent, value),
                    .env_file => spec.env = try pathsFor(arena, parent, value),
                    .project_directory => {
                        spec.directory = try local(arena, parent, value);
                        spec.absolute_directory = std.fs.path.isAbsolute(value.string);
                    },
                }
            },
            else => return error.InvalidInclude,
        }
        if (spec.paths.len == 0) return error.MissingIncludePath;
        if (spec.directory.len == 0) spec.directory = std.fs.path.dirname(spec.paths[0]) orelse ".";
        return spec;
    }

    fn local(arena: Allocator, directory: Str, item: Value) !Str {
        if (item != .string or item.string.len == 0 or std.mem.eql(u8, item.string, "-") or
            std.mem.findAny(u8, item.string, ":\x00\r\n") != null) return error.InvalidIncludePath;
        return std.fs.path.resolveAlloc(arena, &.{ directory, item.string });
    }

    fn pathsFor(arena: Allocator, directory: Str, value: Value) ![]const Str {
        const list: []const Value = if (value == .array) value.array.items else &.{value};
        if (list.len == 0 or list.len > merge.files_max) return error.InvalidIncludePaths;
        const paths = try arena.alloc(Str, list.len);
        for (paths, list) |*path, item| path.* = try local(arena, directory, item);
        return paths;
    }
};

fn load(self: *Loader, parent: *Resolver, spec: Spec, directory: Str) !Map {
    const vars = parent.vars;
    const arena = vars.arena;
    if (spec.paths.len > self.remaining) return error.TooManyIncludes;
    self.remaining -= spec.paths.len;
    const depth = vars.defaults.len;
    std.debug.assert(depth < self.defaults.len);
    const previous = vars.defaults;
    self.defaults[depth] = if (parent.list_variables) .empty else try dotenv.defaults(vars, spec.directory, spec.env);
    vars.defaults = self.defaults[0 .. depth + 1];
    defer vars.defaults = previous;

    // A new environment needs a fresh extends cache. YAML input, events,
    // interpolation and alias expansion stay bounded across the whole tree.
    var resolver = Resolver{
        .vars = vars,
        .budget = parent.budget,
        .remaining = parent.remaining,
        .resolve_paths = parent.resolve_paths,
        .display_paths = parent.display_paths,
        .raw_config = parent.raw_config,
        .list_variables = parent.list_variables,
    };
    var project: Map = .empty;
    for (spec.paths) |path| {
        errdefer std.debug.print("{f}: ", .{std.zig.fmtString(path)});
        for (self.active[0..self.count]) |ancestor| {
            if (std.mem.eql(u8, ancestor, path)) return error.IncludeCycle;
        }
        self.active[self.count] = path;
        self.count += 1;
        defer self.count -= 1;
        const bytes = dotenv.readText(arena, path, resolver.remaining) catch |err| return switch (err) {
            error.EnvFileTooLarge => error.ProjectTooLarge,
            error.InvalidEnvFile, error.OpenEnvFile => error.InvalidIncludePath,
            error.EnvFileChanged => error.ProjectFileChanged,
            else => err,
        };
        resolver.remaining -= bytes.len;
        for (try parser.documents(arena, bytes, resolver.budget)) |*doc| {
            try self.mergeDocument(&resolver, doc, spec.directory, &project);
        }
    }
    if (resolver.external_tags.count() != 0) return error.UnsupportedTag;
    parent.remaining = resolver.remaining;
    const base = if (parent.list_variables) spec.directory else try @import("paths.zig").rebaseDirectory(
        arena,
        directory,
        spec.directory,
        parent.resolve_paths or spec.absolute_directory,
    );
    try prepare(parent, base, &project);
    return project;
}

fn prepare(resolver: *Resolver, directory: Str, project: *Map) !void {
    const vars = resolver.vars;
    const arena = vars.arena;
    var index = project.count();
    while (index > 0) {
        index -= 1;
        const key = project.keys()[index];
        if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "version") or
            std.mem.startsWith(u8, key, "x-")) project.orderedRemoveAt(index);
    }
    if (resolver.list_variables) return;
    try @import("local_volume.zig").rebase(arena, project.*, vars.paths(directory));
    for ([_]Str{ "secrets", "configs" }) |resource| {
        const secrets = project.get(resource) orelse continue;
        if (secrets != .object) return error.ExpectedSecrets;
        for (secrets.object.values()) |secret| {
            if (secret != .object) return error.InvalidSecret;
            if (secret.object.getPtr("file")) |file| {
                if (file.* == .string and @import("paths.zig").homePath(file.string)) continue;
                const path = try Spec.local(arena, directory, file.*);
                file.* = .{ .string = path };
            }
        }
    }
    for ([_]Str{ "services", "jobs" }) |section| {
        const entries = project.get(section) orelse continue;
        try prepareEntries(resolver, directory, entries);
    }
}

fn prepareEntries(resolver: *Resolver, directory: Str, services: Value) !void {
    const vars = resolver.vars;
    const arena = vars.arena;
    if (services != .object) return error.ExpectedServices;
    for (services.object.values()) |*service| {
        if (service.* != .object) return error.ExpectedService;
        if (!resolver.raw_config) if (service.object.getPtr("environment")) |env| {
            const entries = try dotenv.mapping(vars, env.*, false);
            env.* = .{ .object = entries };
        };
        if (service.object.getPtr("build")) |build| {
            if (build.* == .object and !build.object.contains("context"))
                try build.object.put(arena, "context", .{ .string = "." });
        }
        try resolver.rebaseService(directory, service.object);
    }
}

// Malformed paths and exhausted budgets must fail before opening any file.
test "include schema and shared file limits reject invalid projects before IO" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const model = @import("model.zig");
    const cases = [_]struct { Str, anyerror }{
        .{ "include: bad.yml", error.ExpectedIncludes },
        .{ "include: [{project_directory: lib}]", error.MissingIncludePath },
        .{ "include: [{path: []}]", error.InvalidIncludePaths },
        .{ "include: [{path: file, typo: true}]", error.UnknownIncludeField },
        .{ "include: ['-']", error.InvalidIncludePath },
        .{ "include: ['https://example.invalid/project']", error.InvalidIncludePath },
    };
    for (cases) |case| {
        try t.expectError(case[1], model.normalize(arena, case[0], .{ .fallback = "demo" }));
    }
    var diagnostic: model.Diagnostic = .{};
    var loader = Loader{ .diagnostic = &diagnostic, .remaining = 1 };
    var vars = @import("Variables.zig"){ .arena = arena };
    var budget: parser.Budget = .{};
    var resolver = Resolver{ .vars = &vars, .budget = &budget, .remaining = parser.bytes_max };
    try t.expectError(error.TooManyIncludes, loader.load(&resolver, .{
        .paths = &.{ "one.yml", "two.yml" },
    }, "/"));
    try t.expectEqual(0, vars.defaults.len);
}
