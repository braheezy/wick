// Engine v1.52 ImagePush. OCI Distribution v1.1.1 spec.md, Pushing Blobs
// and Pushing Manifests. Publish the tag last, after every blob succeeds.
const std = @import("std");
const image = @import("image.zig");
const pull = @import("../pull.zig");
const server = @import("../server.zig");
const auth = @import("auth.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const Io = std.Io;

pub fn matches(req: server.Request) bool {
    const path = std.mem.sliceTo(req.path, '?');
    return std.mem.eql(u8, req.method, "POST") and std.mem.startsWith(u8, path, "/images/") and std.mem.endsWith(u8, path, "/push");
}

fn target(path: Str, buf: []u8) !image.Ref {
    const marker = "/push?tag=";
    const i = std.mem.indexOf(u8, path, marker) orelse return error.InvalidReference;
    if (i <= "/images/".len) return error.InvalidReference;
    const name = try pull.decode(path["/images/".len..i], buf);
    const ref = try image.Ref.init(name, path[i + marker.len ..]);
    if (ref.pinned()) return error.InvalidReference;
    return ref;
}

pub fn handle(store: image.Store, fd: i32, req: server.Request, cancelled: ?*const std.atomic.Value(bool)) !void {
    var name: [256]u8 = undefined;
    const ref = try target(req.path, &name);
    var label: [224]u8 = undefined;
    const digest = store.readRef(try store.refPath(ref, &label)) catch |err| switch (err) {
        error.FileNotFound => return server.respond(fd, "404 Not Found", "{\"message\":\"Local tag missing\"}"),
        else => return err,
    };
    var secret: [auth.basic_max]u8 = undefined;
    defer @import("../container/runtime_secrets.zig").wipe(&secret);
    var tx = Upload{
        .store = store,
        .ref = ref,
        .digest = digest,
        .registry = .{ .basic = try auth.basic(ref, req.registry_auth, &secret) },
        .progress = .{ .last_ms = .init(Io.Clock.awake.now(store.io).toMilliseconds()) },
    };
    defer tx.registry.deinit();
    tx.run(cancelled) catch |err| {
        std.log.warn("registry push: {s}", .{@errorName(err)});
        return server.respond(fd, "502 Bad Gateway", "{\"message\":\"Registry push failed\"}");
    };
    try server.respond(fd, "200 OK", "{\"status\":\"Pushed\"}\n");
}

const Application = @import("application.zig");
pub const Artifact = struct {
    copy_sources: ?[]Application = null,
    app_index: ?Str = null,
    base: Str,
    blobs: []const Str,
    manifest: Str,
    loopback: bool,

    pub fn upload(self: Artifact, io: Io, a: A, ref: image.Ref, header: Str) !void {
        var secret: [auth.basic_max]u8 = undefined;
        defer @import("../container/runtime_secrets.zig").wipe(&secret);
        var tx = Upload{
            .store = .{ .io = io, .allocator = a, .dir = Io.Dir.cwd() },
            .ref = ref,
            .digest = image.hash(self.manifest),
            .artifact = self,
            .registry = .{ .basic = if (self.loopback) "" else try auth.basic(ref, header, &secret) },
            .progress = .{ .last_ms = .init(Io.Clock.awake.now(io).toMilliseconds()) },
        };
        defer tx.registry.deinit();
        try tx.run(null);
    }

    fn send(self: Artifact, a: A, tx: *Upload) !void {
        if (self.copy_sources) |sources| return Application.copy(a, sources, tx);
        for (self.blobs) |bytes| {
            const digest = try fmt(a, "sha256:{s}", .{image.hash(bytes)});
            try uploadBytes(a, self.base, digest, bytes, tx);
        }
        if (self.app_index) |index| {
            try tx.projectManifest(a, try fmt(a, "sha256:{s}", .{image.hash(self.manifest)}), self.manifest);
            try tx.putManifest(a, try fmt(a, "sha256:{s}", .{image.hash(index)}), Application.index_type, index);
        }
        try tx.projectManifest(a, tx.ref.tag, self.manifest);
    }
};

const Upload = struct {
    artifact: ?Artifact = null,
    store: image.Store,
    ref: image.Ref,
    digest: image.Digest,
    registry: pull.Registry,
    progress: pull.Progress,

    fn run(self: *Upload, cancelled: ?*const std.atomic.Value(bool)) !void {
        const Result = union(enum) { done: anyerror!void, timer: Io.Cancelable!void };
        var results: [2]Result = undefined;
        var pending = Io.Select(Result).init(self.store.io, &results);
        defer pending.cancelDiscard();
        try pending.concurrent(.timer, pull.Progress.watch, .{ &self.progress, self.store.io, cancelled });
        try pending.concurrent(.done, send, .{self});
        switch (try pending.await()) {
            .done => |result| return result,
            .timer => |result| {
                try result;
                return error.PushTimeout;
            },
        }
    }
    fn send(self: *Upload) anyerror!void {
        var arena = std.heap.ArenaAllocator.init(self.store.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        if (self.artifact) |artifact| {
            self.registry.client = .{ .io = self.store.io, .allocator = self.store.allocator, .write_buffer_size = 16384 };
            return artifact.send(a, self);
        }
        const buf = try a.alloc(u8, image.metadata_max + 1);
        const file = try self.store.dir.openFile(self.store.io, &self.digest, .{ .follow_symlinks = false });
        defer file.close(self.store.io);
        const raw = buf[0..try file.readPositionalAll(self.store.io, buf, 0)];
        if (raw.len > image.metadata_max or !std.mem.eql(u8, &image.hash(raw), &self.digest)) return error.CorruptCache;
        self.registry.client = .{ .io = self.store.io, .allocator = self.store.allocator, .write_buffer_size = 16384 };
        try publish(a, self.store, self.ref, raw, self);
    }

    pub fn putBlob(self: *Upload, a: A, digest: Str, data: Str) !void {
        try uploadBytes(a, self.artifact.?.base, digest, data, self);
    }
    // Compose v5.8.1 internal/oci/push.go, PushManifest. Only the
    // project descriptor is eligible for a format retry.
    fn projectManifest(self: *Upload, a: A, selector: Str, data: Str) !void {
        const url = try fmt(a, "{s}/manifests/{s}", .{ self.artifact.?.base, selector });
        const status = @backingInt(try self.call(.PUT, url, Application.manifest_type, data, null, a));
        if (status == 201) return;
        if (status >= 400 and status < 500 and status != 401 and status != 403 and status != 407) return error.ProjectFormatRejected;
        return error.ManifestRejected;
    }

    pub fn putManifest(self: *Upload, a: A, selector: Str, mime: Str, data: Str) !void {
        const url = try fmt(a, "{s}/manifests/{s}", .{ self.artifact.?.base, selector });
        if (try self.call(.PUT, url, mime, data, null, a) != .created) return error.ManifestRejected;
    }

    pub fn call(self: *Upload, method: std.http.Method, url: Str, mime: Str, data: Str, location: ?*Str, arena: A) !std.http.Status {
        const now = Io.Clock.boot.now(self.store.io).nanoseconds;
        const reg = &self.registry;
        const anonymous = self.artifact != null and self.artifact.?.loopback;
        if (!anonymous and (now >= reg.expires_ns or reg.auth_len == 0)) try reg.authorize(self.store, self.ref, now, true);
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = reg.auth[0..reg.auth_len] },
            .{ .name = "Content-Type", .value = mime },
        };
        var req = try reg.client.?.request(method, try std.Uri.parse(url), .{ .redirect_behavior = .unhandled, .keep_alive = false, .extra_headers = if (anonymous) headers[1..] else &headers });
        defer req.deinit();
        if (method == .HEAD) {
            try req.sendBodiless();
        } else {
            req.transfer_encoding = .{ .content_length = data.len };
            var body = try req.sendBody(&.{});
            var offset: usize = 0;
            while (offset < data.len) {
                const end = @min(offset + 1024 * 1024, data.len);
                try body.writer.writeAll(data[offset..end]);
                self.progress.mark(self.store.io);
                offset = end;
            }
            try body.end();
            try req.connection.?.flush();
        }
        const response = try req.receiveHead(&.{});
        self.progress.mark(self.store.io);
        if (location) |out| out.* = try arena.dupe(u8, response.head.location orelse return error.MissingLocation);
        return response.head.status;
    }
};

fn publish(a: A, store: image.Store, ref: image.Ref, raw: Str, tx: anytype) !void {
    const m = try std.json.parseFromSliceLeaky(struct {
        schemaVersion: u32,
        mediaType: Str,
        config: image.Descriptor,
        layers: []const image.Descriptor,
    }, a, raw, .{ .ignore_unknown_fields = true });
    if (m.schemaVersion != 2 or m.layers.len > image.layers_max) return error.InvalidManifest;
    if (!std.mem.eql(u8, m.mediaType, "application/vnd.oci.image.manifest.v1+json") and
        !std.mem.eql(u8, m.mediaType, "application/vnd.docker.distribution.manifest.v2+json")) return error.InvalidManifest;
    const base = try fmt(a, "{s}{s}{s}", .{ ref.endpoint(), ref.prefix(), ref.remoteName() });
    try blob(a, store, base, m.config, tx);
    for (m.layers) |layer| try blob(a, store, base, layer, tx);
    const url = try fmt(a, "{s}/manifests/{s}", .{ base, ref.tag });
    if (try tx.call(.PUT, url, m.mediaType, raw, null, a) != .created) return error.ManifestRejected;
}

fn blob(a: A, store: image.Store, base: Str, desc: image.Descriptor, tx: anytype) !void {
    var map = try store.mapLayer(desc);
    defer map.destroy(store.io);
    try uploadBytes(a, base, desc.digest, map.memory, tx);
}

fn uploadBytes(a: A, base: Str, digest: Str, bytes: Str, tx: anytype) !void {
    const mime = "application/octet-stream";
    const url = try fmt(a, "{s}/blobs/{s}", .{ base, digest });
    switch (try tx.call(.HEAD, url, mime, "", null, a)) {
        .ok => return,
        .not_found => {},
        else => return error.BlobLookupFailed,
    }
    const start = try fmt(a, "{s}/blobs/uploads/", .{base});
    var loc: Str = "";
    if (try tx.call(.POST, start, mime, "", &loc, a) != .accepted) return error.UploadRejected;
    const put = try destination(a, start, loc, digest);
    if (try tx.call(.PUT, put, mime, bytes, null, a) != .created) return error.BlobRejected;
}

fn destination(a: A, start: Str, loc: Str, digest: Str) !Str {
    const path = std.mem.indexOf(u8, start, "/v2/") orelse return error.InvalidLocation;
    const relative = std.mem.startsWith(u8, loc, "/");
    const absolute = if (relative) try std.mem.concat(a, u8, &.{ start[0..path], loc }) else loc;
    defer if (relative) a.free(absolute);
    if (!std.mem.startsWith(u8, absolute, start)) return error.InvalidLocation;
    const id = std.mem.sliceTo(absolute[start.len..], '?');
    if (id.len == 0) return error.InvalidLocation;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidLocation;
    for (absolute) |c| if (c <= 32 or c >= 127 or c == '#' or c == '\\') return error.InvalidLocation;
    const sep: u8 = if (absolute.len == start.len + id.len) '?' else '&';
    return fmt(a, "{s}{c}digest={s}", .{ absolute, sep, digest });
}

test "upload location stays within the original repository" {
    const t = std.testing;
    const start = "https://registry-1.docker.io/v2/org/app/blobs/uploads/";
    for ([_]Str{ "https://example.org/v2/org/app/blobs/uploads/id", "/v2/other/blobs/uploads/id", start ++ "../id", start ++ "a%2Fb", start ++ "id?x=\r\n" }) |bad| {
        try t.expectError(error.InvalidLocation, destination(t.allocator, start, bad, "sha256:abc"));
    }
    var buf: [224]u8 = undefined;
    const ref = try target("/images/docker.io/org/app/push?tag=dev", &buf);
    try t.expectEqualStrings("org/app", ref.name);
    try t.expectError(error.InvalidReference, target("/images/org/app/push?tag=dev&tag=other", &buf));
}

test "push verifies local content, skips present blobs and publishes the tag last" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = image.Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = image.hash("blob");
    try tmp.dir.writeFile(t.io, .{ .sub_path = &key, .data = "blob" });
    const desc = image.Descriptor{ .digest = try fmt(a, "sha256:{s}", .{&key}), .mediaType = "test", .size = 4 };
    const raw = try std.json.Stringify.valueAlloc(a, .{ .schemaVersion = 2, .mediaType = "application/vnd.oci.image.manifest.v1+json", .config = desc, .layers = [_]image.Descriptor{desc} }, .{});
    const Fake = struct {
        count: usize = 0,
        reject: bool = false,
        fn call(self: *@This(), method: std.http.Method, url: Str, _: Str, data: Str, loc: ?*Str, _: A) !std.http.Status {
            const i = self.count;
            self.count += 1;
            const seq = [_]std.http.Method{ .HEAD, .POST, .PUT, .HEAD, .PUT };
            try t.expect(i < seq.len);
            try t.expectEqual(seq[i], method);
            switch (i) {
                0 => return .not_found,
                1 => {
                    loc.?.* = "/v2/org/app/blobs/uploads/id?_state=ok";
                    return .accepted;
                },
                2 => {
                    try t.expect(std.mem.startsWith(u8, url, "https://registry-1.docker.io/v2/org/app/blobs/uploads/id?_state=ok&digest=sha256:"));
                    try t.expectEqualStrings("blob", data);
                    return if (self.reject) .forbidden else .created;
                },
                3 => return .ok,
                else => {
                    try t.expect(std.mem.endsWith(u8, url, "/manifests/dev"));
                    return .created;
                },
            }
        }
    };
    const ref = try image.Ref.parseName("org/app:dev");
    var tx = Fake{};
    try publish(a, store, ref, raw, &tx);
    try t.expectEqual(5, tx.count);
    tx = .{ .reject = true };
    try t.expectError(error.BlobRejected, publish(a, store, ref, raw, &tx));
    try t.expectEqual(3, tx.count);
    try tmp.dir.writeFile(t.io, .{ .sub_path = &key, .data = "oops" });
    tx = .{};
    try t.expectError(error.CorruptCache, publish(a, store, ref, raw, &tx));
    try t.expectEqual(0, tx.count);
}
