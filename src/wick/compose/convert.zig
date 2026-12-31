// Docker Compose v5.8.1 bridge convert. Carry the /in/compose.yaml
// contract over read-only WickConfigs and return /out via Engine v1.52
// ContainerArchive. Never give a transformer access to the host filesystem.
const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;
const Self = @This();
const Config = @import("../container/ConfigFile.zig");
const Engine = @import("execute.zig").Engine;
const io = std.Io.Threaded.global_single_threaded.io();
const files = @import("templates.zig");
const pages = @import("../images/pages.zig");
const cwd = std.Io.Dir.cwd;
const fmt = std.fmt.allocPrint;

images: std.ArrayList(Str) = .empty,
output: Str = "out",
templates: ?Str = null,
yes: bool = false,
dry: ?bool = null,

pub fn parse(a: A, args: []const [:0]const u8, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Self {
    var scanner = @import("../compat/parser.zig").Compose.init(.@"bridge convert", args).reportTo(diagnostic);
    var result: Self = .{};
    while (try scanner.next()) |token| {
        if (token.value.len == 0) return error.Usage;
        switch (token.id orelse return error.Usage) {
            .output => result.output = token.value,
            .templates => result.templates = token.value,
            .@"dry-run" => result.dry = std.mem.eql(u8, token.value, "true"),
            .yes => result.yes = std.mem.eql(u8, token.value, "true"),
            .transformation => {
                if (result.images.items.len == 8) return error.TooManyTransformations;
                _ = try @import("../images/reference.zig").Ref.parseName(token.value);
                try result.images.append(a, token.value);
            },
            else => return error.Usage,
        }
    }
    if (result.images.items.len == 0) try result.images.append(a, "docker/compose-bridge-kubernetes");
    return result;
}

pub fn run(self: Self, a: A, project: std.json.Value, directory: Str, env: std.process.Environ, host: Str, out: *std.Io.Writer) !void {
    try preflight(self.output, self.yes);
    var inputs: Inputs = .{};
    if (self.templates) |path| {
        const dir = try cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        try inputs.read(a, dir, "/templates", 0);
    }
    try loadConfigs(a, project.object, directory, env, inputs.remaining);
    const engine = try a.create(Engine);
    const socket = if (env.getPosix("DOCKER_HOST") == null) try @import("../runtime/local.zig").manage(a, env, .start) else host;
    try engine.init(socket, env);
    try loadImages(a, engine, project.object);
    var yaml: std.Io.Writer.Allocating = .init(a);
    try @import("config_yaml.zig").write(project, &yaml.writer);
    try inputs.add("/in/compose.yaml", yaml.written());
    const buffer = try pages.allocPages(@import("../copy/wire.zig").limit + 1);
    defer pages.freePages(buffer);
    var generated: Outputs = .{};
    for (self.images.items) |image| {
        const archive = try transform(a, engine, image, inputs.items[0..inputs.count], buffer);
        try generated.collect(a, archive);
    }
    if (generated.entries.count() == 0) return error.MissingTransformationOutput;
    cwd().createDir(io, self.output, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
    const dest = try cwd().openDir(io, self.output, .{ .follow_symlinks = false });
    defer dest.close(io);
    var it = generated.entries.iterator();
    while (it.next()) |item| {
        try files.writeOutput(dest, item.key_ptr.*, item.value_ptr.*, self.yes);
        try out.print("{s}/{s}\n", .{ self.output, item.key_ptr.* });
    }
}

// Compose v5.8.1 pkg/bridge/convert.go loadFileObject. Configs travel
// as ordinary metadata. Never materialize secrets in WickConfigs.
fn loadConfigs(a: A, project: std.json.ObjectMap, directory: Str, env: std.process.Environ, budget: usize) !void {
    const configs = project.get("configs") orelse return;
    const root = try cwd().openDir(io, directory, .{ .follow_symlinks = false });
    defer root.close(io);
    var remaining = budget;
    for (configs.object.values()) |*item| {
        const config = &item.object;
        if (config.contains("external")) continue;
        const value: Str = if (config.get("environment")) |key|
            env.getPosix(key.string) orelse ""
        else if (config.get("file")) |file| blk: {
            const relative = try @import("../container/mount.zig").relativeSource(std.mem.trimEnd(u8, directory, "/"), file.string);
            break :blk try @import("dotenv.zig").readBeneath(a, root, relative, remaining);
        } else continue;
        if (value.len > remaining) return error.ConfigTooLarge;
        remaining -= value.len;
        if (value.len != 0) try config.put(a, "content", .{ .string = value });
    }
}

// Docker Compose v5.8.1 pkg/bridge/convert.go loadServiceImageResources.
// ImageInspect's Config is the OCI image config. Keep response-backed
// strings inside this call, since the next Engine request reuses them.
fn imagePorts(a: A, engine: *Engine, name: Str, local_only: bool, exposed: *std.json.ObjectMap) !void {
    _ = try @import("../images/reference.zig").Ref.parseName(name);
    const route = try fmt(a, "/images/{s}/json", .{name});
    const response = &engine.response;
    const body = response.request(engine.path, "GET", route, 200) catch |err| blk: {
        if (err != error.RequestRejected or response.status != 404) return err;
        if (local_only) {
            std.log.warn("image {s} missing locally, build it first to include Dockerfile ports", .{name});
            return;
        }
        try engine.pull(name);
        break :blk try response.request(engine.path, "GET", route, 200);
    };
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const Inspect = struct {
        Config: ?struct { ExposedPorts: ?std.json.Value = null } = null,
    };
    const image = try std.json.parseFromSliceLeaky(Inspect, scratch.allocator(), body, .{ .ignore_unknown_fields = true });
    const config = image.Config orelse return;
    const ports = config.ExposedPorts orelse return;
    if (ports != .object) return error.InvalidImageConfig;
    for (ports.object.keys()) |spec| {
        const raw = std.mem.sliceTo(spec, '/');
        if (raw.len == 0 or std.mem.findNone(u8, raw, "0123456789") != null) return error.InvalidPort;
        const number = std.fmt.parseInt(u16, raw, 10) catch return error.InvalidPort;
        try exposed.put(a, try fmt(a, "{d}", .{number}), .null);
    }
}

fn loadImages(a: A, engine: *Engine, project: std.json.ObjectMap) !void {
    const services = project.get("services") orelse return;
    for (services.object.keys(), services.object.values()) |key, *item| {
        const service = &item.object;
        const name = try @import("model.zig").imageName(a, project, key);
        var exposed: std.json.ObjectMap = .empty;
        if (service.get("expose")) |list| {
            for (list.array.items) |port| try exposed.put(a, port.string, .null);
        }
        try imagePorts(a, engine, name, service.contains("build") and !service.contains("image"), &exposed);
        try service.put(a, "image", .{ .string = name });
        if (service.get("ports")) |list| {
            for (list.array.items) |port| {
                const target = if (port.object.get("target")) |number| number.integer else 0;
                try exposed.put(a, try fmt(a, "{d}", .{target}), .null);
            }
        }
        if (exposed.count() == 0) continue;
        var values = std.json.Array.init(a);
        for (exposed.keys()) |port| try values.append(.{ .string = port });
        try service.put(a, "expose", .{ .array = values });
    }
}

fn preflight(path: Str, yes: bool) !void {
    const base = std.fs.path.basename(path);
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return error.InvalidOutputDirectory;
    const dir = cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer dir.close(io);
    var it = dir.iterate();
    if (!yes and try it.next(io) != null) return error.OutputConfirmationRequired;
}

const Inputs = struct {
    // SAFETY: only items below count are sent to the Engine.
    items: [Config.limit]Config = undefined,
    count: usize = 0,
    remaining: usize = 4096,
    visited: usize = 0,

    fn add(self: *Inputs, target: Str, content: Str) !void {
        if (self.count == self.items.len or content.len > self.remaining) return error.ConfigTooLarge;
        if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidTemplate;
        self.items[self.count] = .{ .target = target, .content = content };
        self.count += 1;
        self.remaining -= content.len;
    }

    fn read(self: *Inputs, a: A, dir: std.Io.Dir, prefix: Str, depth: u8) anyerror!void {
        if (depth >= 15) return error.InvalidTemplate;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (self.visited == 64) return error.TooManyTemplates;
            self.visited += 1;
            const path = try fmt(a, "{s}/{s}", .{ prefix, entry.name });
            try @import("../container/mount.zig").validateSubpath(path[1..]);
            if (entry.kind == .directory) {
                const child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                try self.read(a, child, path, depth + 1);
                continue;
            }
            if (entry.kind != .file) return error.InvalidTemplate;
            const data = try @import("dotenv.zig").readBeneath(a, dir, entry.name, self.remaining);
            try self.add(path, data);
        }
    }
};

fn transform(a: A, engine: *Engine, image: Str, inputs: []const Config, buffer: []u8) !Str {
    const route = try std.mem.concat(a, u8, &.{ @import("wire.zig").images_query, image });
    const snapshot = try engine.read(a, route);
    if (!snapshot.volumes or !snapshot.inline_configs) return error.BridgeRequiresPool;
    if (snapshot.images[0].digest == null) try engine.pull(image);
    const body = try std.json.Stringify.valueAlloc(a, .{
        .Image = image,
        .Env = &[_]Str{"LICENSE_AGREEMENT=true"},
        .HostConfig = .{ .NetworkMode = "none" },
        .WickConfigs = inputs,
        .WickBridgeOutput = true,
    }, .{});
    const id = try @import("../client.zig").createLocal(engine.path, "/create", body, &engine.response);
    const remove = try fmt(a, "/containers/{s}?force=1", .{&id});
    errdefer _ = engine.response.request(engine.path, "DELETE", remove, 204) catch |err| {
        std.log.warn("Bridge container cleanup failed: {s}", .{@errorName(err)});
    };
    try engine.startContainer(&id, image, 1);
    try engine.wait(&id, image);
    const data = try files.download(engine, try fmt(a, "/containers/{s}/archive?path=%2Fout", .{&id}), buffer);
    _ = try engine.response.request(engine.path, "DELETE", remove, 204);
    return data;
}

const Outputs = struct {
    entries: std.StringHashMapUnmanaged(Str) = .empty,
    remaining: usize = @import("../copy/wire.zig").limit,

    fn collect(self: *Outputs, a: A, data: Str) !void {
        if (data.len > self.remaining or data.len < 1024 or data.len % 512 != 0 or
            !std.mem.allEqual(u8, data[data.len - 1024 ..], 0)) return error.InvalidArchive;
        self.remaining -= data.len;
        var reader = std.Io.Reader.fixed(data);
        // SAFETY: Iterator initializes each returned name and link.
        var name: [512]u8 = undefined;
        var link: [512]u8 = undefined;
        var it = std.tar.Iterator.init(&reader, .{ .file_name_buffer = &name, .link_name_buffer = &link });
        for (0..4096) |_| {
            const entry = try it.next() orelse return;
            if (entry.kind == .directory and entry.size == 0) continue;
            if (entry.kind != .file or entry.size > reader.bufferedLen()) return error.InvalidArchive;
            const path = std.mem.cutPrefix(u8, entry.name, "out/") orelse return error.InvalidArchive;
            try files.validate(path);
            var parts = std.mem.splitScalar(u8, path, '/');
            while (parts.next()) |part| {
                if (part[0] == '.' or std.mem.findAny(u8, part, "\r\n\x1b:") != null) return error.InvalidOutputPath;
            }
            if (self.entries.count() >= 4096) return error.TooManyFiles;
            try self.entries.put(a, try a.dupe(u8, path), try a.dupe(u8, reader.buffered()[0..entry.size]));
        }
        return error.TooManyFiles;
    }
};
