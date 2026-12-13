// OCI Distribution v1.1.1 spec.md, Pulling Manifests and Pulling Blobs.
// Docker Registry token authentication, docs.docker.com/reference/api/registry/auth/.
// Anonymous pull scope only. No user-supplied registry, credentials or token endpoint.
const std = @import("std");
const image = @import("image.zig");
const Str = []const u8;
const accept = "application/vnd.oci.image.index.v1+json, " ++
    "application/vnd.docker.distribution.manifest.list.v2+json, " ++
    "application/vnd.oci.image.manifest.v1+json, " ++
    "application/vnd.docker.distribution.manifest.v2+json";

const Hub = struct {
    client: *std.http.Client,
    repository: Str,
    bearer: Str,

    pub fn get(self: *Hub, route: image.Route, selector: Str, buf: []u8) !usize {
        var path: [512]u8 = undefined;
        const url = try std.fmt.bufPrint(
            &path,
            "https://registry-1.docker.io/v2/library/{s}/{s}/{s}",
            .{ self.repository, @tagName(route), selector },
        );
        const media = if (route == .manifests) accept else "application/octet-stream";
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = self.bearer },
            .{ .name = "Accept", .value = media },
        };
        return fetch(self.client, url, &headers, buf, route == .blobs);
    }
};

fn fetch(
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
        .keep_alive = false,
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
        .unauthorized => return error.Unauthorized,
        .too_many_requests => return error.RateLimited,
        .not_found => return error.ImageNotFound,
        else => return error.RegistryFailure,
    }
}

// Keep the foreground worker bounded. Both tasks borrow the store and request
// only until cancelDiscard joins them. A timed-out attempt can be retried.
pub fn download(store: image.Store, ref: image.Ref) ![64]u8 {
    const Io = std.Io;
    const Result = union(enum) { pull: anyerror![64]u8, timer: Io.Cancelable!void };
    var results: [2]Result = undefined;
    var pending = Io.Select(Result).init(store.io, &results);
    defer pending.cancelDiscard();
    try pending.concurrent(.timer, Io.sleep, .{ store.io, .fromSeconds(15), .awake });
    try pending.concurrent(.pull, fetchImage, .{ store, ref });
    switch (try pending.await()) {
        .pull => |result| return result,
        .timer => |result| {
            try result;
            return error.PullTimeout;
        },
    }
}

fn fetchImage(store: image.Store, ref: image.Ref) anyerror![64]u8 {
    try ref.validate();
    var client = std.http.Client{ .io = store.io, .allocator = store.allocator };
    defer client.deinit();
    var path: [512]u8 = undefined;
    const url = try std.fmt.bufPrint(
        &path,
        "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/{s}:pull",
        .{ref.name},
    );
    var body: [16384]u8 = undefined;
    const n = try fetch(&client, url, &.{}, &body, false);
    const parsed = try std.json.parseFromSlice(
        struct { token: Str },
        store.allocator,
        body[0..n],
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const token = parsed.value.token;
    if (token.len == 0 or token.len > 8192) return error.InvalidToken;
    for (token) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.indexOfScalar(u8, "-._~+/=", c) == null) return error.InvalidToken;
    }
    var auth: [8200]u8 = undefined;
    var source = Hub{
        .client = &client,
        .repository = ref.name,
        .bearer = try std.fmt.bufPrint(&auth, "Bearer {s}", .{token}),
    };
    return store.pull(ref, &source);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        std.log.err("usage: zig build wick-pull -- /existing/store alpine latest", .{});
        return error.InvalidArguments;
    }
    const dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const digest = try download(
        .{ .io = init.io, .allocator = init.gpa, .dir = dir },
        .{ .name = args[2], .tag = args[3] },
    );
    std.debug.print("docker.io/library/{s}:{s} linux/arm64 sha256:{s}\n", .{
        args[2], args[3], &digest,
    });
}

// Docker Engine API v1.52 ImageCreate. Accept the canonical form emitted
// by CLI 29.10.2 for docker run, plus the unqualified official image form.
pub fn fromQuery(path: Str) !image.Ref {
    const prefix = "/images/create?fromImage=";
    if (!std.mem.startsWith(u8, path, prefix)) return error.InvalidReference;
    var parts = std.mem.splitSequence(u8, path[prefix.len..], "&tag=");
    const name = parts.first();
    const tag = parts.next() orelse return error.InvalidReference;
    if (parts.next() != null) return error.InvalidReference;
    const official = "docker.io%2Flibrary%2F";
    const ref = image.Ref{
        .name = if (std.mem.startsWith(u8, name, official)) name[official.len..] else name,
        .tag = tag,
    };
    try ref.validate();
    return ref;
}

test "Docker Hub pull query cannot select a different registry or inject parameters" {
    const t = std.testing;
    const prefix = "/images/create?fromImage=";
    const ref = try fromQuery(prefix ++ "docker.io%2Flibrary%2Falpine&tag=latest");
    try t.expectEqualStrings("alpine", ref.name);
    try t.expectEqualStrings("latest", ref.tag);
    for ([_]Str{
        "bad%2Falpine&tag=latest",
        "alpine&tag=latest&tag=b",
        "alpine&tag=../a",
        "alpine&tag=a&platform=amd64",
        "alpine",
    }) |suffix| {
        var buf: [128]u8 = undefined;
        const query = try std.fmt.bufPrint(&buf, prefix ++ "{s}", .{suffix});
        try t.expectError(error.InvalidReference, fromQuery(query));
    }
}
