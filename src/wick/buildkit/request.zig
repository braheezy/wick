// BuildKit v0.26.2 client/solve.go and cmd/buildctl/build/{output,secret}.go.
// Only user-selected paths are added to the session's capability maps.
const std = @import("std");
const u = @import("../runtime/util.zig");
const A = u.A;
const Str = u.Str;
const eq = u.eq;
const p = @import("proto.zig");
const t = p.tags;
const Request = @This();
const Map = std.StringHashMapUnmanaged(Str);
pub const Destination = struct { path: Str, local: bool };
a: A,
io: std.Io,
env: std.process.Environ,
directory: ?Str,
attrs: Map = .empty,
locals: Map = .empty,
secrets: Map = .empty,
agents: Map = .empty,
stores: Map = .empty,
writable: Map = .empty,
cache_tags: Map = .empty,
outputs: std.ArrayList(?Destination) = .empty,
exporters: std.ArrayList(Str) = .empty,
cache: std.ArrayList(struct { import: bool, data: Str }) = .empty,
imports: std.json.Array,
quiet: bool = false,
check: bool = false,
progress_name: Str = "build",

pub fn init(a: A, io: std.Io, env: std.process.Environ, directory: ?Str) Request {
    return .{ .a = a, .io = io, .env = env, .directory = directory, .imports = std.json.Array.init(a) };
}
pub fn path(r: Request, value: Str) !Str {
    if (value.len == 0 or std.mem.findScalar(u8, value, 0) != null) return error.InvalidBuildPath;
    if (std.fs.path.isAbsolute(value)) return value;
    return std.fs.path.join(r.a, &.{ r.directory orelse ".", value });
}
pub fn local(r: *Request, key: Str, value: Str) !void {
    try r.locals.put(r.a, key, try r.path(value));
}
pub fn opt(r: *Request, key: Str, value: Str) !void {
    try r.attrs.put(r.a, key, value);
}
pub fn layout(r: *Request, key: Str, value: Str) !void {
    try r.stores.put(r.a, try u.fmt(r.a, "oci:{s}", .{key}), try r.path(value));
}
pub const Fields = struct {
    values: Map = .empty,
    pub fn parse(a: A, input: Str) !Fields {
        var fields = Fields{};
        var s = input;
        while (s.len > 0) {
            const quoted = s[0] == '"';
            const part = if (quoted) std.mem.sliceTo(s[1..], '"') else std.mem.sliceTo(s, ',');
            const len = part.len + @as(usize, if (quoted) 2 else 0);
            if (len > s.len or (len < s.len and s[len] != ',')) return error.InvalidBuildAttribute;
            s = if (len == s.len) "" else s[len + 1 ..];
            const key = u.key(part);
            if (key.len == 0 or key.len == part.len or fields.values.contains(key)) return error.InvalidBuildAttribute;
            try fields.values.put(a, key, part[key.len + 1 ..]);
        }
        return fields;
    }
    fn pop(f: *Fields, key: Str) ?Str {
        return (f.values.fetchRemove(key) orelse return null).value;
    }
    fn encode(f: Fields, a: A, kind: Str) !Str {
        comptime {
            std.debug.assert(t.Exporter.Type == t.CacheOptionsEntry.Type);
            std.debug.assert(t.Exporter.Attrs == t.CacheOptionsEntry.Attrs);
        }
        var out = p.Encode{ .a = a };
        try out.put(t.Exporter.Type, kind);
        var it = f.values.iterator();
        while (it.next()) |v| try out.pair(t.Exporter.Attrs, v.key_ptr.*, v.value_ptr.*);
        return out.data();
    }
};
pub fn secret(r: *Request, s: Str) !void {
    var f = try Fields.parse(r.a, s);
    const id = f.pop("id") orelse return error.MissingSecretId;
    const kind = f.pop("type") orelse "";
    const src = f.pop("src") orelse f.pop("source");
    var env = f.pop("env");
    if (eq(u8, kind, "env")) env = env orelse src orelse id else if (!u.is(kind, "", "file")) return error.UnsupportedSecret;
    if (f.values.count() != 0 or id.len == 0 or r.secrets.contains(id)) return error.InvalidSecret;
    const bytes = if (env) |name| r.env.getPosix(name) orelse return error.MissingSecretEnvironment else if (src == null and r.env.getPosix(id) != null) r.env.getPosix(id).? else try u.read(r.a, r.io, try r.path(src orelse id), 500 * 1024);
    if (bytes.len > 500 * 1024) return error.SecretTooLarge;
    try r.secrets.put(r.a, id, bytes);
}
pub fn ssh(r: *Request, grant: @import("ssh.zig").Grant) !void {
    const id = grant.id;
    if (id.len == 0 or r.agents.contains(id)) return error.InvalidAgent;
    const source = if (grant.path.len == 0)
        r.env.getPosix("SSH_AUTH_SOCK") orelse return error.MissingSshAgent
    else
        grant.path;
    if (source.len == 0 or std.mem.findScalar(u8, source, 0) != null)
        return error.InvalidBuildPath;
    // Compose file paths are normalized before Bake. CLI paths are relative
    // to the invoking client, independent of the Dockerfile context.
    const socket = try std.fs.path.resolve(r.a, &.{
        try std.process.currentPathAlloc(r.io, r.a), source,
    });
    if ((try u.cwd.statFile(r.io, socket, .{})).kind != .unix_domain_socket) return error.ExpectedSshAgentSocket;
    try r.agents.put(r.a, id, socket);
}
pub fn output(r: *Request, s: Str) !void {
    try r.exportFields(try Fields.parse(r.a, s));
}

// Resolve the exporter by exact field name. A destination or a tag may
// contain a comma, and the type need not be the first key in a Bake map.
pub fn imageOutput(r: *Request, s: Str, names: Str, tar: Str, attested: bool) !bool {
    var fields = try Fields.parse(r.a, s);
    const kind = fields.values.get("type") orelse return error.ExpectedExporter;
    if (eq(u8, kind, "cacheonly")) return false;
    if (eq(u8, kind, "registry")) {
        try fields.values.put(r.a, "type", "image");
        try fields.values.put(r.a, "push", "true");
    }
    const docker = eq(u8, kind, "docker");
    if (docker and attested) return error.UnsupportedAttestationDockerExporter;
    if (docker or u.is(kind, "registry", "image")) {
        if (names.len != 0) try fields.values.put(r.a, "name", names);
    }
    const load = docker and !fields.values.contains("dest");
    if (load) try fields.values.put(r.a, "dest", tar);
    try r.exportFields(fields);
    return load;
}

fn exportFields(r: *Request, fields: Fields) !void {
    var f = fields;
    const kind = f.pop("type") orelse return error.ExpectedExporter;
    const dest = f.pop("dest");
    var target: ?Destination = null;
    if (u.is(kind, "docker", "oci") or u.is(kind, "local", "tar")) {
        const directory = eq(u8, kind, "local");
        const file = dest orelse if (directory) return error.MissingDestination else "-";
        if (eq(u8, f.values.get("tar") orelse "true", "false")) {
            if (eq(u8, file, "-") or r.stores.contains("export")) return error.InvalidLayout;
            try r.stores.put(r.a, "export", try r.path(file));
            try r.writable.put(r.a, "export", try r.path(file));
        } else target = .{ .path = if (eq(u8, file, "-")) file else try r.path(file), .local = directory };
    } else if (dest != null) return error.InvalidDestination;
    try r.outputs.append(r.a, target);
    try r.exporters.append(r.a, try f.encode(r.a, kind));
}
pub fn cacheOption(r: *Request, import: bool, s: Str) !void {
    var f = try Fields.parse(r.a, s);
    const kind = f.pop("type") orelse return error.UnknownCacheType;
    if (eq(u8, kind, "local")) {
        const key = if (import) "src" else "dest";
        const dir = f.values.get(key) orelse return error.MissingCacheDirectory;
        const root = try r.path(dir);
        const id = try u.fmt(r.a, "local:{s}", .{dir});
        const tag = f.values.get("tag") orelse "latest";
        if (tag.len == 0) return error.InvalidCacheTag;
        const explicit: Str = f.values.get("digest") orelse "";
        if (import and explicit.len == 0) {
            const cache_index = @import("cache_index.zig");
            const index = u.read(r.a, r.io, try u.fmt(r.a, "{s}/index.json", .{root}), cache_index.max_bytes) catch |err| switch (err) {
                error.FileNotFound => return,
                else => return err,
            };
            try f.values.put(r.a, "digest", try cache_index.digest(try u.parse(r.a, index), tag));
        }
        try r.stores.put(r.a, id, root);
        if (!import) {
            try r.writable.put(r.a, id, root);
            try r.cache_tags.put(r.a, id, tag);
        }
    }
    if (import) {
        var attrs = u.V{ .object = .empty };
        var it = f.values.iterator();
        while (it.next()) |v| try u.put(r.a, &attrs, v.key_ptr.*, .{ .string = v.value_ptr.* });
        try r.imports.append(try u.parse(r.a, try u.json(r.a, .{ .Type = kind, .Attrs = attrs })));
    }
    try r.cache.append(r.a, .{ .import = import, .data = try f.encode(r.a, kind) });
}
// BuildKit v0.26.2 frontend/dockerui/requests.go: HandleSubrequest.
pub fn enableLint(r: *Request) !void {
    std.debug.assert(r.exporters.items.len == 0);
    try r.opt("requestid", "frontend.lint");
    try r.opt("frontend.caps", "moby.buildkit.frontend.subrequests");
    r.check = true;
}

pub fn encode(r: *Request, ref: Str, session: Str) !Str {
    var out = p.Encode{ .a = r.a };
    try out.put(t.SolveRequest.Ref, ref);
    try out.put(t.SolveRequest.Session, session);
    try out.put(t.SolveRequest.Frontend, "dockerfile.v0");
    if (r.imports.items.len != 0) try r.opt("cache-imports", try u.json(r.a, r.imports.items));
    var it = r.attrs.iterator();
    while (it.next()) |v| try out.pair(t.SolveRequest.FrontendAttrs, v.key_ptr.*, v.value_ptr.*);
    for (r.exporters.items) |exp| try out.put(t.SolveRequest.Exporters, exp);
    var cache = p.Encode{ .a = r.a };
    for (r.cache.items) |entry| try cache.put(if (entry.import) t.CacheOptions.Imports else t.CacheOptions.Exports, entry.data);
    try out.put(t.SolveRequest.Cache, cache.data());
    return out.data();
}

test "SolveRequest references its session without encoding local paths or secrets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = Request.init(a, std.testing.io, .empty, null);
    try r.local("context", "/private/path");
    try r.secrets.put(a, "test", "sensitive-value");
    try r.output("type=docker,dest=/tmp/result,\"name=first,second\"");
    try r.opt("target", "app");
    const data = try r.encode("ref", "id");
    try std.testing.expectEqualStrings("id", try p.get(data, t.SolveRequest.Session));
    try std.testing.expectEqualStrings("dockerfile.v0", try p.get(data, t.SolveRequest.Frontend));
    for ([_]Str{ "/private/path", "sensitive-value", "/tmp/result" }) |hidden| try std.testing.expect(std.mem.indexOf(u8, data, hidden) == null);
    const exporter = try p.get(data, t.SolveRequest.Exporters);
    try std.testing.expectEqualStrings("docker", try p.get(exporter, t.Exporter.Type));
    try std.testing.expectEqualStrings("first,second", try p.get(try p.get(exporter, t.Exporter.Attrs), 18));
}

test "lint solve uses frontend subrequest without image exporters" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var request = Request.init(a, std.testing.io, .empty, null);
    try request.enableLint();
    const data = try request.encode("ref", "session");
    try std.testing.expect(request.check);
    try std.testing.expectEqualStrings("", try p.get(data, t.SolveRequest.Exporters));
    var rows = p.Decode{ .rest = data };
    var found_request = false;
    var found_capability = false;
    while (try rows.next()) |row| {
        if (row.tag != t.SolveRequest.FrontendAttrs) continue;
        const key = try p.get(row.data, 10);
        if (eq(u8, key, "requestid")) {
            try std.testing.expectEqualStrings("frontend.lint", try p.get(row.data, 18));
            found_request = true;
        }
        if (eq(u8, key, "frontend.caps")) {
            try std.testing.expectEqualStrings(
                "moby.buildkit.frontend.subrequests",
                try p.get(row.data, 18),
            );
            found_capability = true;
        }
    }
    try std.testing.expect(found_request);
    try std.testing.expect(found_capability);
}

test "registry image exporter carries both tags without a local import destination" {
    const testing = std.testing;
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var request = Request.init(a, testing.io, .empty, null);
    const names = "127.0.0.1:5019/test/image:dev,127.0.0.1:5019/test/image:extra";
    try testing.expect(!try request.imageOutput("type=registry", names, "/tmp/result", false));
    try testing.expectEqual(1, request.outputs.items.len);
    try testing.expectEqual(null, request.outputs.items[0]);
    const data = try request.encode("ref", "session");
    const exporter = try p.get(data, t.SolveRequest.Exporters);
    try testing.expectEqualStrings("image", try p.get(exporter, t.Exporter.Type));
    var rows = p.Decode{ .rest = exporter };
    var attributes: Map = .empty;
    while (try rows.next()) |row| {
        if (row.tag != t.Exporter.Attrs) continue;
        try attributes.put(a, try p.get(row.data, 10), try p.get(row.data, 18));
    }
    try testing.expectEqualStrings(names, attributes.get("name").?);
    try testing.expectEqualStrings("true", attributes.get("push").?);
}

test "explicit attestations require an exporter capable of retaining the index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var request = Request.init(arena.allocator(), std.testing.io, .empty, null);
    try std.testing.expectError(error.UnsupportedAttestationDockerExporter, request.imageOutput(
        "type=docker",
        "test:dev",
        "image.tar",
        true,
    ));
    try std.testing.expectError(error.UnsupportedAttestationDockerExporter, request.imageOutput(
        "type=docker,dest=archive.tar",
        "test:dev",
        "image.tar",
        true,
    ));
    try std.testing.expectEqual(@as(usize, 0), request.exporters.items.len);
    try std.testing.expect(!(try request.imageOutput(
        "type=oci,dest=archive.tar",
        "test:dev",
        "image.tar",
        true,
    )));
    try std.testing.expect(!(try request.imageOutput(
        "type=registry",
        "test:dev",
        "image.tar",
        true,
    )));
    try std.testing.expect(try request.imageOutput(
        "type=docker",
        "test:dev",
        "image.tar",
        false,
    ));
}

test "SSH session grants reject missing agents and non-socket sources" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var request = Request.init(storage.allocator(), std.testing.io, .empty, null);
    try std.testing.expectError(error.MissingSshAgent, request.ssh(.{}));
    try std.testing.expectError(
        error.ExpectedSshAgentSocket,
        request.ssh(.{ .path = "/dev/null" }),
    );
    try std.testing.expectError(error.InvalidBuildPath, request.ssh(.{ .path = "bad\x00path" }));
    try std.testing.expectEqual(@as(usize, 0), request.agents.count());
}
