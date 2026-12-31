// Docker Compose v5.8.1 internal/publish/publish.go and OCI image-spec
// v1.1.1 manifest.md. Only source bytes and explicit file layers go on wire.
const std = @import("std");
const Self = @This();
const Str = []const u8;
const A = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const eq = std.mem.eql;
const image = @import("../images/image.zig");
const Artifact = @import("../images/push.zig").Artifact;
const registry = @import("../runtime/registry.zig");
const yaml = @import("parse.zig");

files: std.json.ObjectMap = .empty,
app: bool = false,
target: Str = "",
legacy: bool = false,
automatic: bool = true,
yes: bool = false,
dry: ?bool = null,
local: bool = false,
lock: bool = false,
env_files: bool = false,

pub fn parse(args: []const [:0]const u8, diagnostic: ?*@import("../compat/Diagnostic.zig")) !Self {
    var scanner = @import("../compat/parser.zig").Compose.init(.publish, args).reportTo(diagnostic);
    var result: Self = .{};
    while (try scanner.next()) |token| {
        const value = token.value;
        if (value.len == 0) return error.Usage;
        const on = eq(u8, value, "true");
        switch (token.id orelse {
            if (result.target.len != 0) return error.Usage;
            result.target = value;
            continue;
        }) {
            .@"oci-version" => {
                result.automatic = false;
                result.legacy = eq(u8, value, "1.0");
                if (!result.legacy and !eq(u8, value, "1.1")) return error.Usage;
            },
            .app => result.app = on,
            .yes => result.yes = on,
            .@"insecure-registry" => result.local = on,
            .@"dry-run" => result.dry = on,
            .@"with-env" => result.env_files = on,
            .@"resolve-image-digests" => result.lock = on,
            else => return error.Usage,
        }
    }
    if (result.target.len == 0) return error.Usage;
    return result;
}

const Destination = struct {
    ref: image.Ref,
    base: Str,
    loopback: bool = false,
};

fn destination(self: Self, a: A, insecure: []const Str) !Destination {
    const host = std.mem.sliceTo(self.target, '/');
    if (std.mem.startsWith(u8, host, "127.0.0.1:")) {
        if (host.len == self.target.len) return error.InvalidReference;
        var allowed = self.local;
        for (insecure) |item| {
            if (eq(u8, item, host)) allowed = true;
        }
        if (!allowed) return error.InvalidReference;
        const tag = try image.Ref.buildTag(a, self.target, true);
        const split = std.mem.lastIndexOfScalar(u8, tag, ':').?;
        const name = tag[host.len + 1 .. split];
        return .{ .ref = .{ .name = name, .tag = tag[split + 1 ..] }, .base = try fmt(a, "http://{s}/v2/{s}", .{ host, name }), .loopback = true };
    }
    const ref = try image.Ref.parseName(self.target);
    if (ref.pinned()) return error.InvalidReference;
    return .{ .ref = ref, .base = try fmt(a, "{s}{s}{s}", .{ ref.endpoint(), ref.prefix(), ref.remoteName() }) };
}

const Annotation = struct {
    @"com.docker.compose.file": ?Str = null,
    @"com.docker.compose.envfile": ?Str = null,
    @"com.docker.compose.extends": ?Str = null,
    @"com.docker.compose.version": Str = "5.8.1",
};
const Descriptor = struct {
    mediaType: Str,
    digest: Str,
    size: usize,
    data: Str,
    annotations: ?Annotation,
};
const Bundle = struct {
    a: A,
    files: std.json.ObjectMap,
    env_files: bool,
    blobs: std.ArrayList(Str) = .empty,
    layers: std.ArrayList(Descriptor) = .empty,
    remaining: usize = 2 * 1024 * 1024,

    fn add(self: *Bundle, mime: Str, data: Str, annotation: ?Annotation) !Descriptor {
        if (self.blobs.items.len >= 64 or data.len > self.remaining) return error.ProjectTooLarge;
        self.remaining -= data.len;
        try self.blobs.append(self.a, data);
        const enc = std.base64.standard.Encoder;
        const desc = Descriptor{ .mediaType = mime, .digest = try fmt(self.a, "sha256:{s}", .{image.hash(data)}), .size = data.len, .data = enc.encode(try self.a.alloc(u8, enc.calcSize(data.len)), data), .annotations = annotation };
        if (annotation != null) try self.layers.append(self.a, desc);
        return desc;
    }
    fn file(self: *Bundle, name: Str, data: Str) !void {
        for (self.layers.items) |layer| {
            if (eq(u8, layer.annotations.?.@"com.docker.compose.file" orelse "", name)) return error.DuplicateFile;
        }
        _ = try self.add("application/vnd.docker.compose.file+yaml", data, .{ .@"com.docker.compose.file" = name });
    }
    fn environment(self: *Bundle, dir: Str, entry: *std.json.Value) !void {
        const path = if (entry.* == .object) entry.object.getPtr("path") orelse return error.InvalidEnvFile else entry;
        if (path.* != .string) return error.InvalidEnvFile;
        const name = path.string;
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "/$\x00") != null or eq(u8, name, ".") or eq(u8, name, "..")) return error.InvalidEnvFile;
        const alias = try fmt(self.a, "{s}.env", .{image.hash(name)});
        path.* = .{ .string = alias };
        for (self.layers.items) |layer| {
            if (eq(u8, layer.annotations.?.@"com.docker.compose.envfile" orelse "", alias)) return;
        }
        const bytes = @import("dotenv.zig").readFile(self.a, try std.fs.path.join(self.a, &.{ dir, name }), 65536, false) catch |err| {
            if (err == error.FileNotFound and entry.* == .object) {
                if (entry.object.get("required")) |required| {
                    if (!(@import("yaml_scalar.zig").boolean(required) orelse true)) return;
                }
            }
            return err;
        };
        _ = try self.add("application/vnd.docker.compose.envfile", bytes, .{ .@"com.docker.compose.envfile" = alias });
    }
    // Compose v5.8.1 internal/publish/publish.go processExtends.
    fn extendedName(self: *Bundle, name: Str) !Str {
        if (!self.files.contains(name)) return error.InvalidExtendsFile;
        return fmt(self.a, "{s}.yaml", .{image.hash(name)});
    }

    fn rewriteExtends(self: *Bundle, service: std.json.ObjectMap) !bool {
        const spec = service.get("extends") orelse return false;
        if (spec != .object) return false;
        const path = spec.object.getPtr("file") orelse return false;
        if (path.* != .string) return error.InvalidExtendsFile;
        path.* = .{ .string = try self.extendedName(path.string) };
        return true;
    }

    fn source(self: *Bundle, dir: Str, data: Str) !Str {
        if (!self.env_files and self.files.count() == 0) return data;
        var budget: yaml.Budget = .{};
        const docs = try yaml.documents(self.a, data, &budget);
        var changed = false;
        for (docs) |doc| {
            if (doc.root != .object) return error.InvalidProject;
            if (doc.tags.count() != 0) return error.UnsupportedTag;
            for ([_]Str{ "services", "jobs" }) |section| {
                const services = doc.root.object.get(section) orelse continue;
                if (try self.rewriteFiles(dir, services)) changed = true;
            }
        }
        if (!changed) return data;
        var output: std.Io.Writer.Allocating = .init(self.a);
        for (docs, 0..) |doc, i| {
            if (i != 0) try output.writer.writeAll("\n---\n");
            try std.json.Stringify.value(doc.root, .{}, &output.writer);
        }
        return output.written();
    }

    fn rewriteFiles(self: *Bundle, dir: Str, services: std.json.Value) !bool {
        if (services != .object) return error.InvalidProject;
        var changed = false;
        for (services.object.values()) |service| {
            if (service != .object) continue;
            if (try self.rewriteExtends(service.object)) changed = true;
            if (!self.env_files) continue;
            const entry = service.object.getPtr("env_file") orelse continue;
            changed = true;
            if (entry.* == .array) {
                for (entry.array.items) |*item| try self.environment(dir, item);
            } else try self.environment(dir, entry);
        }
        return changed;
    }
};

pub fn run(self: Self, a: A, project: std.json.Value, env: std.process.Environ, inputs: []const Str, paths: []const [:0]const u8, insecure: []const Str, dry: bool) !void {
    const dest = try self.destination(a, insecure);
    const push = @import("push.zig");
    const targets = try push.publication(a, project);
    const sources: []Source = if (self.app) try self.sourcesFor(a, project, dest) else &.{};
    const preview = self.dry orelse dry;
    if (!preview and !self.yes) return error.PublishRequiresYes;
    var bundle = Bundle{ .a = a, .files = self.files, .env_files = self.env_files };
    const config = try bundle.add("application/vnd.oci.empty.v1+json", "{}", null);
    const dir = std.fs.path.dirname(paths[0]) orelse ".";
    for (inputs, paths) |data, path| {
        const name = if (eq(u8, path, "-")) "compose.yaml" else std.fs.path.basename(path);
        try bundle.file(name, try bundle.source(dir, data));
    }
    for (self.files.keys(), self.files.values()) |filename, bytes| {
        try bundle.file(try bundle.extendedName(filename), try bundle.source(dir, bytes.string));
        bundle.layers.items[bundle.layers.items.len - 1].annotations.?.@"com.docker.compose.extends" = "true";
    }
    if (preview) return;
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    const header = if (dest.loopback) "" else try (try registry.load(a, io, env)).authHeader(dest.ref);
    const options = push.Options{ .failures = true };
    try options.upload(a, targets, env, null);
    if (self.app) try copyImages(a, io, env, dest, header, sources, project);
    if (self.lock or self.app) {
        const lock = @import("lock_images.zig");
        if (!self.app) try lock.resolveProject(a, project, env, false);
        var output: std.Io.Writer.Allocating = .init(a);
        try lock.renderLock(a, project, .{ .json = false, .quiet = false, .interpolate = true, .path = "" }, &output.writer);
        try bundle.file("image-digests.yaml", output.written());
    }
    const project_artifact = try artifactFor(&bundle, config, dest, self.legacy, sources);
    project_artifact.upload(io, std.heap.page_allocator, dest.ref, header) catch |err| {
        if (!self.automatic or err != error.ProjectFormatRejected) return err;
        // The empty config and all layers are byte-identical in both versions.
        var fallback = try artifactFor(&bundle, config, dest, true, sources);
        fallback.blobs = &.{};
        try fallback.upload(io, std.heap.page_allocator, dest.ref, header);
        std.log.warn("registry rejected OCI 1.1, published as OCI 1.0", .{});
    };
}

fn artifactFor(bundle: *const Bundle, original: Descriptor, dest: Destination, legacy: bool, sources: []const Source) !Artifact {
    const a = bundle.a;
    var config = original;
    if (legacy) config.mediaType = "application/vnd.docker.compose.config.empty.v1+json";
    const manifest = try std.json.Stringify.valueAlloc(a, .{
        .schemaVersion = 2,
        .mediaType = "application/vnd.oci.image.manifest.v1+json",
        .artifactType = if (legacy) @as(?Str, null) else "application/vnd.docker.compose.project",
        .config = config,
        .layers = bundle.layers.items,
    }, .{ .emit_null_optional_fields = false });
    return Artifact{ .app_index = if (sources.len != 0) try Source.index(a, sources, manifest, legacy) else null, .base = dest.base, .blobs = bundle.blobs.items, .manifest = manifest, .loopback = dest.loopback };
}

const Source = @import("../images/application.zig");

fn sourceFor(self: Self, a: A, raw: Str, dest: Destination) !Source {
    const host = std.mem.sliceTo(raw, '/');
    if (std.mem.startsWith(u8, host, "127.0.0.1:")) {
        // A project cannot direct a registry request to an arbitrary local port.
        if (host.len == raw.len or !dest.loopback or !eq(u8, host, std.mem.sliceTo(self.target, '/'))) return error.InvalidReference;
        const named = std.mem.sliceTo(raw, '@');
        const tag = try image.Ref.buildTag(a, named, true);
        const split = std.mem.lastIndexOfScalar(u8, tag, ':').?;
        const repo = tag[host.len + 1 .. split];
        var selector = tag[split + 1 ..];
        if (named.len != raw.len) {
            selector = raw[named.len + 1 ..];
            _ = try @import("../images/reference.zig").key(selector);
        }
        return .{ .ref = .{ .name = repo, .tag = selector }, .base = try fmt(a, "http://{s}/v2/{s}", .{ host, repo }), .host = "127.0.0.1", .repository = repo, .loopback = true };
    }
    const ref = try image.Ref.parseName(raw);
    const repo = try fmt(a, "{s}{s}", .{ ref.prefix(), ref.remoteName() });
    return .{ .ref = ref, .base = try fmt(a, "{s}{s}", .{ ref.endpoint(), repo }), .host = if (ref.gitlab()) "registry.gitlab.com" else "docker.io", .repository = repo, .loopback = false };
}

fn sourcesFor(self: Self, a: A, project: std.json.Value, dest: Destination) ![]Source {
    var list: std.ArrayList(Source) = .empty;
    for ([_]Str{ "services", "jobs" }) |section| {
        const entries = project.object.get(section) orelse continue;
        for (entries.object.values()) |entry| {
            const name = entry.object.get("image") orelse return error.MissingImage;
            if (list.items.len >= 128) return error.ApplicationTooLarge;
            try list.append(a, try self.sourceFor(a, name.string, dest));
        }
    }
    if (list.items.len == 0) return error.MissingImage;
    return list.items;
}

fn copyImages(a: A, io: std.Io, env: std.process.Environ, dest: Destination, header: Str, sources: []Source, project: std.json.Value) !void {
    var config: ?registry = null;
    for (sources) |*src| {
        if (src.loopback) continue;
        if (config == null) config = try registry.load(a, io, env);
        src.header = try config.?.authHeader(src.ref);
    }
    const transfer = Artifact{ .copy_sources = sources, .base = dest.base, .loopback = dest.loopback, .manifest = "", .blobs = &.{} };
    try transfer.upload(io, std.heap.page_allocator, dest.ref, header);
    var i: usize = 0;
    for ([_]Str{ "services", "jobs" }) |section| {
        const entries = project.object.get(section) orelse continue;
        for (entries.object.values()) |entry| {
            const src = sources[i];
            i += 1;
            const value = entry.object.getPtr("image").?;
            const name = if (src.loopback) std.mem.sliceTo(value.string, '@') else try fmt(a, "{s}/{s}", .{ src.host, src.repository });
            const suffix: Str = if (src.loopback or src.ref.pinned()) "" else try fmt(a, ":{s}", .{src.ref.tag});
            value.string = try fmt(a, "{s}{s}@sha256:{s}", .{ name, suffix, src.digest });
        }
    }
}
