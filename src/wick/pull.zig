// OCI Distribution v1.1.1 spec.md, Pulling Manifests and Pulling Blobs.
// Docker Registry token authentication, docs.docker.com/reference/api/registry/auth/.
// GitLab.com /v2/ Bearer challenge, verified 2026-12-19. The two token
// authorities are fixed and never taken from user input or redirects.
const wipe = @import("container/runtime_secrets.zig").wipe;
const std = @import("std");
const image = @import("images/image.zig");
const Str = []const u8;
pub const idle_seconds = 120;

// Docker Engine API v1.52 ImageCreate JSON messages. The download task
// exclusively borrows the response socket until the watchdog and task join.
// Defer the 200 header until layer work so auth and lookup retain HTTP errors.
pub const Output = struct {
    fd: i32,
    send: *const fn (i32, Str) anyerror!void,
    started: bool = false,
    aggregate: bool = false,
    meter: Meter = .{},

    fn update(self: *Output, digest: Str, status: Str, current: usize, total: usize) !void {
        var bytes: [512]u8 = @splat(0);
        var writer = std.Io.Writer.fixed(&bytes);
        const detail = struct { current: usize, total: usize };
        const progress: ?detail = if (total == 0) null else .{ .current = current, .total = total };
        try std.json.Stringify.value(.{
            .id = digest[7..19],
            .status = status,
            .progressDetail = progress,
            .wickTransfer = if (self.aggregate) self.meter.sample(current) else null,
        }, .{ .emit_null_optional_fields = false }, &writer);
        try writer.writeByte('\n');
        if (!self.started) {
            self.started = true;
            try self.send(self.fd, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n");
        }
        try self.send(self.fd, writer.buffered());
    }
};

// The download and watchdog borrow this value until Select.cancelDiscard
// joins both tasks. Only the timestamp crosses threads.
pub const Progress = struct {
    last_ms: std.atomic.Value(i64),
    output: ?*Output = null,
    digest: Str = "",

    pub fn mark(self: *Progress, io: std.Io) void {
        self.last_ms.store(std.Io.Clock.awake.now(io).toMilliseconds(), .monotonic);
    }

    fn stalled(self: *const Progress, now_ms: i64) bool {
        return now_ms -| self.last_ms.load(.monotonic) >= idle_seconds * std.time.ms_per_s;
    }

    pub fn watch(self: *const Progress, io: std.Io, cancelled: ?*const std.atomic.Value(bool)) std.Io.Cancelable!void {
        while (true) {
            if (cancelled) |flag| if (flag.load(.monotonic)) return error.Canceled;
            try std.Io.sleep(io, .fromSeconds(1), .awake);
            if (self.stalled(std.Io.Clock.awake.now(io).toMilliseconds())) return;
        }
    }
};

const token_max = 8 * 1024;
pub const accept = "application/vnd.oci.image.index.v1+json, " ++
    "application/vnd.docker.distribution.manifest.list.v2+json, " ++
    "application/vnd.oci.image.manifest.v1+json, " ++
    "application/vnd.docker.distribution.manifest.v2+json";

// RFC 9110 sections 13.1.2 and 15.4.5. Send a quoted SHA-256 validator
// for exactly one repository/tag and the same Accept representation.
// Registries using different entity tags return 200 as usual.
const Index = struct {
    const capacity = 32 * 1024;
    repository: [96]u8 = undefined,
    repository_len: usize = 0,
    tag: [96]u8 = undefined,
    tag_len: usize = 0,
    data: [capacity]u8 = undefined,
    len: usize = 0,
    etag: [73]u8 = undefined,

    fn matches(self: *const Index, repository: Str, tag: Str) bool {
        return self.len != 0 and std.mem.eql(u8, repository, self.repository[0..self.repository_len]) and
            std.mem.eql(u8, tag, self.tag[0..self.tag_len]);
    }

    fn save(self: *Index, repository: Str, tag: Str, data: Str) void {
        self.len = 0;
        if (data.len == 0 or data.len > capacity) return;
        @memcpy(self.repository[0..repository.len], repository);
        self.repository_len = repository.len;
        @memcpy(self.tag[0..tag.len], tag);
        self.tag_len = tag.len;
        @memcpy(self.data[0..data.len], data);
        self.etag = "\"sha256:".* ++ image.hash(data) ++ "\"".*;
        self.len = data.len;
    }
};

// Bounded per-registry hints for immutable private blobs. A metadata change
// forces SHA-256 again. Launch always verifies content independently.
const Verified = struct {
    const Stamp = struct {
        digest: image.Digest,
        inode: std.Io.File.INode,
        changed: i96,
        modified: i96,
    };
    entries: [64]?Stamp = @splat(null),
    next: usize = 0,

    pub fn hit(self: *Verified, digest: image.Digest, stat: std.Io.File.Stat) bool {
        for (self.entries) |entry| {
            const old = entry orelse continue;
            if (old.inode == stat.inode and old.changed == stat.ctime.nanoseconds and
                old.modified == stat.mtime.nanoseconds and std.mem.eql(u8, &old.digest, &digest))
                return true;
        }
        return false;
    }

    pub fn remember(self: *Verified, digest: image.Digest, stat: std.Io.File.Stat) void {
        self.entries[self.next] = .{
            .digest = digest,
            .inode = stat.inode,
            .changed = stat.ctime.nanoseconds,
            .modified = stat.mtime.nanoseconds,
        };
        self.next = (self.next + 1) % self.entries.len;
    }
};

// OCI image-spec v1.1.1 manifest.md. Predict missing payloads by full
// digest, then correct each prediction when the store opens that layer.
// Transfers are serial per image. Concurrent pulls can fill the cache.
// No predictions participate in content verification or admission.
const Meter = struct {
    after: [image.layers_max]u128 = @splat(0),
    layers: u8 = 0,
    index: u8 = 0,
    cached: u8 = 0,
    received: u128 = 0,
    active: u64 = 0,
    partial: u64 = 0,

    fn plan(self: *Meter, store: image.Store, layers: []const image.Descriptor) !void {
        std.debug.assert(layers.len <= image.layers_max);
        // A registry reconnect may retry an incomplete layer.
        self.* = .{ .layers = @intCast(layers.len), .received = self.received + self.partial };
        var missing: u128 = 0;
        var i = layers.len;
        while (i > 0) {
            i -= 1;
            self.after[i] = missing;
            const layer = layers[i];
            const digest = try image.key(layer.digest);
            for (layers[0..i]) |prior| {
                if (std.mem.eql(u8, prior.digest, layer.digest)) break;
            } else {
                const stat = store.dir.statFile(store.io, &digest, .{ .follow_symlinks = false }) catch |err| {
                    if (err == error.Canceled) return err;
                    missing += layer.size;
                    continue;
                };
                if (stat.kind != .file or stat.size != layer.size) missing += layer.size;
            }
        }
    }

    fn sample(self: *const Meter, current: u64) ?@import("progress/transfer.zig") {
        const total = self.received + self.active + self.after[self.index];
        if (total > std.math.maxInt(u64)) return null;
        return .{ .layer = self.index + 1, .layers = self.layers, .cached = self.cached, .downloaded = @intCast(self.received + current), .total = @intCast(total) };
    }
};

test "meter excludes duplicate and cached payloads and counts bytes retried" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = image.Store{ .io = t.io, .allocator = t.allocator, .dir = tmp.dir };
    const cached: image.Digest = @splat('a');
    const missing: image.Digest = @splat('b');
    try tmp.dir.writeFile(t.io, .{ .sub_path = &cached, .data = "abc" });
    const hit = image.Descriptor{ .mediaType = "", .digest = "sha256:" ++ cached, .size = 3 };
    const miss = image.Descriptor{ .mediaType = "", .digest = "sha256:" ++ missing, .size = 40 };
    const layers = [_]image.Descriptor{ hit, miss, miss, hit };
    var meter = Meter{};
    try meter.plan(store, &layers);
    try t.expectEqual(40, meter.sample(0).?.total);
    meter.index = 1;
    meter.active = miss.size;
    meter.partial = 10;
    try t.expectEqual(40, meter.sample(10).?.total);
    try meter.plan(store, &layers);
    const retry = meter.sample(0).?;
    try t.expectEqual(10, retry.downloaded);
    try t.expectEqual(50, retry.total);
    meter.received = std.math.maxInt(u64);
    try t.expect(meter.sample(0) == null);
}

const Hub = struct {
    index: *Index,
    client: *std.http.Client,
    ref: image.Ref,
    bearer: Str,
    unchanged: bool = false,
    registry_ns: i96 = 0,
    verified: *Verified,
    progress: *Progress,

    pub fn planLayers(self: *Hub, store: image.Store, layers: []const image.Descriptor) !void {
        const output = self.progress.output orelse return;
        if (output.aggregate) try output.meter.plan(store, layers);
    }

    // Stream at most the declared size, including on the CDN hop.
    pub fn streamLayer(self: *Hub, digest: Str, size: usize, out: *std.Io.Writer) !void {
        var path: [512]u8 = undefined;
        const pattern = "{s}{s}{s}/blobs/{s}";
        const url = try std.fmt.bufPrint(&path, pattern, .{
            self.ref.endpoint(),   self.ref.prefix(),
            self.ref.remoteName(), digest,
        });
        const auth = [_]std.http.Header{.{ .name = "Authorization", .value = self.bearer }};
        const start = std.Io.Clock.boot.now(self.client.io);
        defer self.registry_ns += start.durationTo(std.Io.Clock.boot.now(self.client.io)).toNanoseconds();
        self.progress.digest = digest;
        if (self.progress.output) |output| {
            output.meter.active = size;
            try output.update(digest, "Pulling fs layer", 0, 0);
        }
        try stream(self.client, url, &auth, size, out, self.progress);
    }

    pub fn layerDone(self: *Hub, digest: Str, fresh: bool) !void {
        if (self.progress.output) |output| {
            const meter = &output.meter;
            if (!fresh) meter.cached += 1;
            meter.received += meter.active;
            meter.active = 0;
            meter.partial = 0;
            try output.update(digest, if (fresh) "Pull complete" else "Already exists", 0, 0);
            meter.index += 1;
        }
    }

    fn stream(
        client: *std.http.Client,
        url: Str,
        headers: []const std.http.Header,
        size: usize,
        out: *std.Io.Writer,
        progress: *Progress,
    ) anyerror!void {
        var req = try client.request(.GET, try std.Uri.parse(url), .{
            .redirect_behavior = .unhandled,
            .extra_headers = headers,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
        });
        defer req.deinit();
        try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        switch (response.head.status) {
            .ok => {},
            .temporary_redirect, .found => {
                const location = response.head.location orelse return error.MissingLocation;
                if (headers.len == 0 or !std.mem.startsWith(u8, location, "https://"))
                    return error.UnexpectedRedirect;
                return stream(client, location, &.{}, size, out, progress);
            },
            .unauthorized => return error.Unauthorized,
            else => return error.LayerDownloadFailed,
        }
        if (response.head.content_length) |n| if (n != size) return error.SizeMismatch;
        const reader = response.reader(&.{});
        var remaining = size;
        var next_ms: i64 = 0;
        while (remaining != 0) {
            const n = try reader.stream(out, .limited(remaining));
            if (n != 0) progress.mark(client.io);
            remaining -= n;
            if (progress.output) |output| {
                output.meter.partial = size - remaining;
                const now = progress.last_ms.load(.monotonic);
                if (remaining == 0 or now >= next_ms) {
                    try output.update(progress.digest, "Downloading", size - remaining, size);
                    next_ms = now + 100;
                }
            }
        }
        var extra: [1]u8 = undefined;
        if (try reader.readSliceShort(&extra) != 0) return error.SizeMismatch;
    }

    pub fn get(self: *Hub, route: image.Route, selector: Str, buf: []u8) !usize {
        var path: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(
            &path,
            "{s}{s}{s}/{s}/{s}",
            .{ self.ref.endpoint(), self.ref.prefix(), self.ref.remoteName(), @tagName(route), selector },
        );
        const media = if (route == .manifests) accept else "application/octet-stream";
        const root = route == .manifests and std.mem.indexOfScalar(u8, selector, ':') == null;
        const cached = root and self.index.matches(self.ref.name, selector);
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = self.bearer },
            .{ .name = "Accept", .value = media },
            .{ .name = "If-None-Match", .value = &self.index.etag },
        };
        const count: usize = if (cached) 3 else 2;
        const start = std.Io.Clock.boot.now(self.client.io);
        defer {
            const end = std.Io.Clock.boot.now(self.client.io);
            self.registry_ns += start.durationTo(end).toNanoseconds();
        }
        const n = fetch(self.client, url, headers[0..count], buf, route == .blobs) catch |err| {
            if (err != error.NotModified or !cached) return err;
            if (self.index.len > buf.len) return error.InvalidSize;
            @memcpy(buf[0..self.index.len], self.index.data[0..self.index.len]);
            self.unchanged = true;
            return self.index.len;
        };
        self.progress.mark(self.client.io);
        if (root) self.index.save(self.ref.name, selector, buf[0..n]);
        return n;
    }
};

pub fn fetch(
    client: *std.http.Client,
    url: Str,
    headers: []const std.http.Header,
    buf: []u8,
    allow_cdn: bool,
) !usize {
    var req = try client.request(.GET, try std.Uri.parse(url), .{
        .redirect_behavior = .unhandled,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = headers,
        .keep_alive = true,
    });
    defer req.deinit();
    try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    var writer = std.Io.Writer.fixed(buf);
    switch (response.head.status) {
        .ok => return response.reader(&.{}).streamRemaining(&writer),
        .temporary_redirect, .found => {
            // Docker Hub serves layers from a signed CDN URL. Never forward the bearer.
            if (!allow_cdn) return error.UnexpectedRedirect;
            const location = response.head.location orelse return error.MissingLocation;
            if (!std.mem.startsWith(u8, location, "https://")) return error.InsecureRedirect;
            const result = try client.fetch(.{
                .location = .{ .url = location },
                .response_writer = &writer,
                .redirect_behavior = .not_allowed,
                .headers = .{ .accept_encoding = .{ .override = "identity" } },
            });
            if (result.status != .ok) return error.LayerDownloadFailed;
            return writer.buffered().len;
        },
        .not_modified => {
            // RFC 9112 §6.3(1). Zig 0.17 Request.deinit drains a GET
            // using these fields, but a 304 never carries a message body.
            req.response_transfer_encoding = .none;
            req.response_content_length = 0;
            return error.NotModified;
        },
        .unauthorized => return error.Unauthorized,
        .too_many_requests => return error.RateLimited,
        .not_found => return error.ImageNotFound,
        else => return error.RegistryFailure,
    }
}

// One owner per pull worker or serial Docker endpoint. The pull task borrows this state
// only until cancelDiscard joins it, including on timeout. No global tokens.
pub const Registry = struct {
    client: ?std.http.Client = null,
    index: ?*Index = null,
    verified: Verified = .{},
    repository: [96]u8 = undefined,
    repository_len: usize = 0,
    auth: ["Bearer ".len + token_max]u8 = undefined,
    auth_len: usize = 0,
    expires_ns: i96 = 0,
    basic: Str = "",

    pub fn deinit(self: *Registry) void {
        if (self.index) |index| self.client.?.allocator.destroy(index);
        if (self.client) |*client| client.deinit();
        wipe(&self.auth);
        self.* = .{};
    }

    fn valid(self: *const Registry, name: Str, now_ns: i96) bool {
        return self.auth_len != 0 and now_ns < self.expires_ns and
            std.mem.eql(u8, name, self.repository[0..self.repository_len]);
    }

    pub fn download(self: *Registry, store: image.Store, ref: image.Ref, cancelled: ?*const std.atomic.Value(bool), output: ?*Output) ![64]u8 {
        try ref.validate();
        const Io = std.Io;
        const Result = union(enum) { pull: anyerror![64]u8, timer: Io.Cancelable!void };
        var progress = Progress{ .last_ms = .init(Io.Clock.awake.now(store.io).toMilliseconds()), .output = output };
        var results: [2]Result = undefined;
        var pending = Io.Select(Result).init(store.io, &results);
        errdefer self.deinit();
        defer pending.cancelDiscard();
        try pending.concurrent(.timer, Progress.watch, .{ &progress, store.io, cancelled });
        try pending.concurrent(.pull, fetchImage, .{ self, store, ref, &progress });
        switch (try pending.await()) {
            .pull => |result| return result,
            .timer => |result| {
                try result;
                return error.PullTimeout;
            },
        }
    }

    // DistributionInspect resolves the registry root, including a multi-platform index.
    // It never publishes a reference or downloads configs and layers.
    pub fn inspect(self: *Registry, store: image.Store, ref: image.Ref, buffer: []u8) !usize {
        const Io = std.Io;
        const Result = union(enum) { manifest: anyerror!usize, timer: Io.Cancelable!void };
        var progress = Progress{ .last_ms = .init(Io.Clock.awake.now(store.io).toMilliseconds()) };
        var results: [2]Result = undefined;
        var pending = Io.Select(Result).init(store.io, &results);
        defer pending.cancelDiscard();
        try pending.concurrent(.timer, Progress.watch, .{ &progress, store.io, null });
        try pending.concurrent(.manifest, fetchRoot, .{ self, store, ref, buffer });
        switch (try pending.await()) {
            .manifest => |result| return result,
            .timer => |result| {
                try result;
                return error.PullTimeout;
            },
        }
    }

    fn fetchRoot(self: *Registry, store: image.Store, ref: image.Ref, buffer: []u8) anyerror!usize {
        try ref.validate();
        std.debug.assert(self.client == null);
        self.client = .{
            .io = store.io,
            .allocator = store.allocator,
            .write_buffer_size = token_max + 2 * 1024,
        };
        try self.authenticate(store, ref, std.Io.Clock.boot.now(store.io).nanoseconds);
        var path: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(&path, "{s}{s}{s}/manifests/{s}", .{
            ref.endpoint(), ref.prefix(), ref.remoteName(), ref.tag,
        });
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = self.auth[0..self.auth_len] },
            .{ .name = "Accept", .value = accept },
        };
        return fetch(&self.client.?, url, &headers, buffer, false);
    }

    fn fetchImage(self: *Registry, store: image.Store, ref: image.Ref, progress: *Progress) anyerror![64]u8 {
        const reused = self.client != null and self.basic.len == 0;
        return self.attempt(store, ref, progress) catch |err| {
            if (!reused) return err;
            // Retry a rejected token or closed idle connection once. Preserve
            // the stall timer and never bypass verification or rate limits.
            switch (err) {
                error.Unauthorized, error.HttpConnectionClosing, error.ReadFailed, error.WriteFailed, error.HttpRequestTruncated, error.ConnectionResetByPeer => {},
                else => return err,
            }
            self.deinit();
            return self.attempt(store, ref, progress);
        };
    }

    fn attempt(self: *Registry, store: image.Store, ref: image.Ref, progress: *Progress) ![64]u8 {
        if (self.client == null) self.client = .{
            .io = store.io,
            .allocator = store.allocator,
            // Zig 0.17 std.http.Client defaults to 1 KiB. Keep the bearer,
            // validator and request line together until sendBodiless flushes.
            .write_buffer_size = token_max + 2 * 1024,
            .connection_pool = .{ .free_size = 3 },
        };
        const start = std.Io.Clock.boot.now(store.io);
        if (!self.valid(ref.name, start.nanoseconds)) try self.authenticate(store, ref, start.nanoseconds);
        progress.mark(store.io);
        const authenticated = std.Io.Clock.boot.now(store.io);
        if (self.index == null) {
            self.index = try store.allocator.create(Index);
            self.index.?.* = .{};
        }
        var source = Hub{
            .index = self.index.?,
            .verified = &self.verified,
            .progress = progress,
            .client = &self.client.?,
            .ref = ref,
            .bearer = self.auth[0..self.auth_len],
        };
        const digest = try store.pull(ref, &source);
        const end = std.Io.Clock.boot.now(store.io);
        const local_ns = authenticated.durationTo(end).toNanoseconds() - source.registry_ns;
        std.log.info("pull auth_ms={d} registry_us={d} local_us={d} unchanged={}", .{
            start.durationTo(authenticated).toMilliseconds(),
            @divTrunc(source.registry_ns, std.time.ns_per_us),
            @divTrunc(local_ns, std.time.ns_per_us),
            source.unchanged,
        });
        return digest;
    }

    fn authenticate(self: *Registry, store: image.Store, ref: image.Ref, start_ns: i96) !void {
        return self.authorize(store, ref, start_ns, false);
    }

    pub fn authorize(self: *Registry, store: image.Store, ref: image.Ref, start_ns: i96, push: bool) !void {
        var path: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(
            &path,
            "{s}&scope=repository:{s}{s}:pull{s}",
            .{ if (ref.gitlab()) "https://gitlab.com/jwt/auth?service=container_registry" else "https://auth.docker.io/token?service=registry.docker.io", ref.prefix(), ref.remoteName(), if (push) ",push" else "" },
        );
        var body: [16384]u8 = undefined;
        defer wipe(&body);
        const auth = [_]std.http.Header{.{ .name = "Authorization", .value = self.basic }};
        const n = try fetch(&self.client.?, url, if (self.basic.len == 0) &.{} else &auth, &body, false);
        const parsed = try std.json.parseFromSlice(
            struct { token: Str, expires_in: u32 = 60 },
            store.allocator,
            body[0..n],
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();
        const token = parsed.value.token;
        if (token.len == 0 or token.len > token_max) return error.InvalidToken;
        for (token) |c| {
            if (std.ascii.isAlphanumeric(c)) continue;
            if (std.mem.indexOfScalar(u8, "-._~+/=", c) == null) return error.InvalidToken;
        }
        const bearer = try std.fmt.bufPrint(&self.auth, "Bearer {s}", .{token});
        self.auth_len = bearer.len;
        @memcpy(self.repository[0..ref.name.len], ref.name);
        self.repository_len = ref.name.len;
        // Docker Registry token authentication, expires_in. Start the
        // lease before the request, allow clock skew and cap at four minutes.
        const ttl_s: i96 = @min(240, parsed.value.expires_in -| 15);
        self.expires_ns = start_ns + ttl_s * std.time.ns_per_s;
    }
};

test "index revalidation isolates repositories and tags and replaces changed content" {
    const t = std.testing;
    var index = Index{};
    try t.expect(!index.matches("alpine", "latest"));
    index.save("alpine", "latest", "abc");
    try t.expectEqualStrings("\"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"", &index.etag);
    try t.expect(index.matches("alpine", "latest"));
    try t.expect(!index.matches("alpine", "edge"));
    try t.expect(!index.matches("busybox", "latest"));
    const previous = index.etag;
    index.save("alpine", "latest", "changed");
    try t.expect(!std.mem.eql(u8, &previous, &index.etag));
    try t.expectEqualStrings("changed", index.data[0..index.len]);
    const large: [Index.capacity + 1]u8 = @splat(1);
    index.save("alpine", "latest", &large);
    try t.expect(!index.matches("alpine", "latest"));
}

test "pull authorization is scoped to one repository and expires at the deadline" {
    var registry = Registry{};
    defer registry.deinit();
    try std.testing.expect(!registry.valid("alpine", 0));
    @memcpy(registry.repository[0..6], "alpine");
    registry.repository_len = 6;
    registry.auth_len = 8;
    registry.expires_ns = 100;
    try std.testing.expect(registry.valid("alpine", 99));
    try std.testing.expect(!registry.valid("alp", 99));
    try std.testing.expect(!registry.valid("busybox", 99));
    try std.testing.expect(!registry.valid("alpine", 100));
    registry.deinit();
    try std.testing.expect(!registry.valid("alpine", 99));
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        std.log.err("usage: zig build wick-pull -- /existing/store alpine latest", .{});
        return error.InvalidArguments;
    }
    const dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const lock = try image.lockStore(init.io, dir);
    defer lock.close(init.io);
    var registry = Registry{};
    defer registry.deinit();
    const ref = try image.Ref.init(args[2], args[3]);
    const digest = try registry.download(
        .{ .io = init.io, .allocator = init.gpa, .dir = dir },
        ref,
        null,
        null,
    );
    std.debug.print("docker.io/{s}{s}:{s} linux/arm64 sha256:{s}\n", .{
        ref.prefix(), ref.name, ref.tag, &digest,
    });
}

// Docker Engine API v1.52 ImageCreate. Accept the canonical form emitted
// by CLI 29.10.2 for docker run, plus the unqualified official image form.
pub fn decode(raw: Str, buffer: []u8) !Str {
    if (raw.len > buffer.len) return error.InvalidReference;
    @memcpy(buffer[0..raw.len], raw);
    return std.Uri.percentDecodeInPlace(buffer[0..raw.len]);
}

pub fn fromQuery(path: Str, buffer: []u8) !image.Ref {
    const prefix = "/images/create?fromImage=";
    if (!std.mem.startsWith(u8, path, prefix)) return error.InvalidReference;
    const query = path[prefix.len..];
    if (query.len > buffer.len) return error.InvalidReference;
    // Split before decoding so escaped delimiters cannot introduce parameters.
    var params = std.mem.splitScalar(u8, query, '&');
    const name_encoded = params.first();
    const name = try decode(name_encoded, buffer);
    var tag: ?Str = null;
    var platform: ?Str = null;
    // percentDecodeInPlace can return a suffix of its input buffer.
    var next = buffer[name_encoded.len..];
    while (params.next()) |param| {
        if (std.mem.startsWith(u8, param, "tag=") and tag == null) {
            tag = try decode(param[4..], next);
            next = next[param.len - 4 ..];
        } else if (std.mem.startsWith(u8, param, "platform=") and platform == null) {
            platform = try decode(param[9..], next);
            next = next[param.len - 9 ..];
        } else return error.InvalidReference;
    }
    const ref = try image.Ref.init(name, tag orelse return error.InvalidReference);
    try image.validatePullPlatform(platform orelse "");
    return ref;
}

pub fn queryRef(query: Str, buffer: []u8) !image.Ref {
    const parts = try decode(query, buffer);
    const at = std.mem.find(u8, parts, "&tag=") orelse return error.InvalidReference;
    return image.Ref.init(parts[0..at], parts[at + 5 ..]);
}

test "Docker Hub pull query cannot select a different registry or inject parameters" {
    const t = std.testing;
    const prefix = "/images/create?fromImage=";
    var decoded: [512]u8 = undefined;
    const ref = try fromQuery(prefix ++ "docker.io%2Flibrary%2Falpine&tag=latest", &decoded);
    try t.expectEqualStrings("alpine", ref.name);
    try t.expectEqualStrings("latest", ref.tag);
    for ([_]Str{
        "docker.io%2Fnetworkstatic%2Fiperf3", "networkstatic%2fiperf3", "networkstatic/iperf3",
    }) |name| {
        var buf: [128]u8 = undefined;
        const query = try std.fmt.bufPrint(&buf, prefix ++ "{s}&tag=latest", .{name});
        const user = try fromQuery(query, &decoded);
        try t.expectEqualStrings("networkstatic/iperf3", user.name);
    }
    for ([_]Str{
        "bad.io%2Falpine&tag=latest",
        "x%252Fy&tag=latest",
        "x%2F..%2Fa&tag=latest",
        "alpine&tag=latest&tag=b",
        "alpine&tag=../a",
        "alpine&tag=a&platform=linux/arm64&platform=linux/arm64",
        "alpine&tag=a%26platform=linux/arm64",
        "alpine%26platform=linux/arm64&tag=a",
        "alpine",
    }) |suffix| {
        var buf: [128]u8 = undefined;
        const query = try std.fmt.bufPrint(&buf, prefix ++ "{s}", .{suffix});
        try t.expectError(error.InvalidReference, fromQuery(query, &decoded));
    }
}

test "pull selectors accept only the supported Linux ARM64 platform" {
    const t = std.testing;
    var decoded: [512]u8 = undefined;
    const prefix = "/images/create?fromImage=docker.io%2Flibrary%2Falpine&";
    var request: [128]u8 = undefined;
    for ([_]Str{
        "tag=latest&platform=linux/arm64",
        "platform=linux%2Farm64%2Fv8&tag=latest",
        "tag=latest&platform=",
    }) |query| {
        const path = try std.fmt.bufPrint(&request, "{s}{s}", .{ prefix, query });
        const ref = try fromQuery(path, &decoded);
        try t.expectEqualStrings("alpine", ref.name);
        try t.expectEqualStrings("latest", ref.tag);
    }
    for ([_]Str{
        "tag=latest&platform=linux/amd64",
        "platform=linux/arm64/v9&tag=latest",
        "platform=windows/arm64&tag=latest",
        "platform=linux/arm64,linux/amd64&tag=latest",
    }) |query| {
        const path = try std.fmt.bufPrint(&request, "{s}{s}", .{ prefix, query });
        try t.expectError(error.UnsupportedPullPlatform, fromQuery(path, &decoded));
    }
}

test "progress keeps a long pull alive until the last byte stalls" {
    var progress = Progress{ .last_ms = .init(0) };
    for (1..61) |minute| {
        const now: i64 = @intCast(minute * std.time.ms_per_min);
        try std.testing.expect(!progress.stalled(now));
        progress.last_ms.store(now, .monotonic);
    }
    try std.testing.expect(progress.stalled(std.time.ms_per_hour + idle_seconds * std.time.ms_per_s));
}

test "engine shutdown interrupts the registry watchdog without waiting for a stall" {
    const cancelled = std.atomic.Value(bool).init(true);
    const progress = Progress{ .last_ms = .init(0) };
    try std.testing.expectError(error.Canceled, progress.watch(std.testing.io, &cancelled));
}
