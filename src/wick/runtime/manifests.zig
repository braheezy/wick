// OCI Distribution v1.1 Pulling/Pushing Manifests and RFC 6750 bearer challenges.
// Authorization may only cross to a registry's known token authority.
const std = @import("std");
const u = @import("util.zig");
const Str = u.Str;
const A = u.A;
const V = u.V;
const eq = u.eq;
const fmt = u.fmt;
const Config = @import("registry.zig");
const media = "application/vnd.oci.image.index.v1+json";
const Response = struct { data: Str, challenge: ?Str = null };
fn http(a: A, client: *std.http.Client, url: Str, auth: Str, body: ?Str) !Response {
    if (std.mem.indexOfAny(u8, auth, "\r\n") != null or auth.len > 16384) return error.InvalidAuthorization;
    const headers = [_]std.http.Header{
        .{ .name = "Accept", .value = media ++ ", application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json" },
        .{ .name = "Content-Type", .value = media },
        .{ .name = "Authorization", .value = auth },
    };
    var req = try client.request(if (body == null) .GET else .PUT, try std.Uri.parse(url), .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = headers[0..if (auth.len == 0) @as(usize, 2) else 3],
    });
    defer req.deinit();
    if (body) |b| try req.sendBodyComplete(try a.dupe(u8, b)) else try req.sendBodiless();
    var res = try req.receiveHead(&.{});
    if (res.head.status == .unauthorized) {
        var it = res.head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "www-authenticate")) return .{ .data = "", .challenge = try a.dupe(u8, header.value) };
        }
        return error.RegistryDenied;
    }
    if (@backingInt(res.head.status) / 100 != 2) return error.RegistryRejected;
    return .{ .data = try res.reader(&.{}).allocRemaining(a, .limited(4 << 20)) };
}
fn tokenUrl(a: A, host: Str, challenge: Str) !Str {
    if (!std.ascii.startsWithIgnoreCase(challenge, "Bearer ")) return error.RegistryDenied;
    var realm: ?Str = null;
    var rest = challenge[7..];
    var out: std.Io.Writer.Allocating = .init(a);
    while (rest.len != 0) {
        const key = u.key(rest);
        if (key.len == 0 or key.len == rest.len) return error.BadChallenge;
        rest = rest[key.len + 1 ..];
        // A single quoted scope can include multiple actions, e.g. pull,push.
        const value = if (std.mem.cutPrefix(u8, rest, "\"")) |quoted| blk: {
            const end = std.mem.findScalar(u8, quoted, '"') orelse return error.BadChallenge;
            rest = quoted[end + 1 ..];
            break :blk quoted[0..end];
        } else blk: {
            const part = std.mem.sliceTo(rest, ',');
            rest = rest[part.len..];
            break :blk part;
        };
        if (rest.len != 0) {
            if (rest[0] != ',') return error.BadChallenge;
            rest = std.mem.trimStart(u8, rest[1..], " \t");
        }
        if (eq(u8, key, "realm")) {
            realm = value;
            continue;
        }
        if (!u.is(key, "service", "scope")) continue;
        try out.writer.print("{c}{s}={s}", .{ @as(u8, if (out.written().len == 0) '?' else '&'), key, try u.encode(a, value) });
    }
    const url = realm orelse return error.BadChallenge;
    const authority = std.mem.cutPrefix(u8, url, "https://") orelse return error.InvalidAuthority;
    const target = std.mem.sliceTo(authority, '/');
    const other: Str = if (eq(u8, host, "registry-1.docker.io")) "auth.docker.io" else if (eq(u8, host, "registry.gitlab.com")) "gitlab.com" else host;
    if (!u.is(target, host, other)) return error.InvalidAuthority;
    return fmt(a, "{s}{s}", .{ url, out.written() });
}
pub fn request(cfg: Config, server: Str, path: Str, creds: Config.Credentials, body: ?Str) !Str {
    const host = if (eq(u8, server, Config.hub)) "registry-1.docker.io" else server;
    const domain = std.mem.sliceTo(host, ':');
    if (domain.len == 0) return error.InvalidAuthority;
    for (domain) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-') return error.InvalidAuthority;
    if (host.len != domain.len) _ = try std.fmt.parseInt(u16, host[domain.len + 1 ..], 10);
    const a = cfg.a;
    const url = try fmt(a, "{s}://{s}{s}", .{ if (u.is(domain, "localhost", "127.0.0.1")) "http" else "https", host, path });
    var client = std.http.Client{ .io = cfg.io, .allocator = std.heap.page_allocator, .write_buffer_size = 32768 };
    defer client.deinit();
    const auth = if (creds.username.len == 0) "" else try fmt(a, "Basic {s}", .{try Config.encode(a, creds)});
    const result = try http(a, &client, url, auth, body);
    const challenge = result.challenge orelse return result.data;
    const token = try http(a, &client, try tokenUrl(a, host, challenge), auth, null);
    const data = try u.parse(a, token.data);
    const bearer = u.field(data, "token") catch try u.field(data, "access_token");
    const final = try http(a, &client, url, try fmt(a, "Bearer {s}", .{bearer}), body);
    if (final.challenge != null) return error.RegistryDenied;
    return final.data;
}
const Ref = struct {
    server: Str,
    base: Str,
    path: Str,
    fn parse(a: A, image: Str) !Ref {
        if (image.len == 0 or std.mem.indexOfAny(u8, image, " ?#\r\n") != null) return error.InvalidImage;
        var repo = std.mem.sliceTo(image, '@');
        var tag: Str = "latest";
        if (repo.len < image.len) {
            tag = image[repo.len + 1 ..];
        } else if (std.mem.findScalarLast(u8, repo, ':')) |i| {
            if (std.mem.findScalar(u8, repo[i..], '/') == null) {
                tag = repo[i + 1 ..];
                repo = repo[0..i];
            }
        }
        const first = std.mem.sliceTo(repo, '/');
        var server: Str = Config.hub;
        if (first.len < repo.len and (std.mem.indexOfAny(u8, first, ".:") != null or eq(u8, first, "localhost"))) {
            if (!eq(u8, first, "docker.io")) server = first;
            repo = repo[first.len + 1 ..];
        }
        const library = eq(u8, server, Config.hub) and std.mem.findScalar(u8, repo, '/') == null;
        const base = try fmt(a, "/v2/{s}{s}/", .{ if (library) "library/" else "", repo });
        return .{ .server = server, .base = base, .path = try fmt(a, "{s}manifests/{s}", .{ base, tag }) };
    }
};
// BuildKit validates and routes remote push names. This key is only for
// Compose's duplicate-output check, never for local image-store routing.
pub fn pushTagKey(a: A, image: Str) !Str {
    if (std.mem.indexOfScalar(u8, image, '@') != null) return error.InvalidBuildTag;
    const ref = try Ref.parse(a, image);
    return fmt(a, "{s}{s}", .{ ref.server, ref.path });
}
fn descriptor(cfg: Config, ref: Ref, creds: Config.Credentials, data: Str, doc: V) !V {
    const digest = try u.field(u.get(doc, "config") orelse return error.MissingConfig, "digest");
    const bytes = try request(cfg, ref.server, try fmt(cfg.a, "{s}blobs/{s}", .{ ref.base, digest }), creds, null);
    if (!eq(u8, digest, try fmt(cfg.a, "sha256:{s}", .{&u.hash(bytes)}))) return error.ConfigDigestMismatch;
    const config = try u.parse(cfg.a, bytes);
    var platform = V{ .object = .empty };
    for ([_]Str{ "os", "architecture", "variant" }) |key| if (u.get(config, key)) |v| try u.put(cfg.a, &platform, key, v);
    return u.parse(cfg.a, try u.json(cfg.a, .{ .digest = try fmt(cfg.a, "sha256:{s}", .{&u.hash(data)}), .mediaType = try u.field(doc, "mediaType"), .size = data.len, .platform = platform }));
}
fn inspect(a: A, image: Str, data: Str, doc: V, raw: bool, template: ?Str) !void {
    if (raw) return @import("../client.zig").writeAll(1, data);
    if (template) |pattern| {
        var out: std.Io.Writer.Allocating = .init(a);
        var obj = V{ .object = .empty };
        try u.put(a, &obj, "Manifest", doc);
        try @import("inspect.zig").render(&out.writer, obj, pattern);
        return u.line(a, out.written());
    }
    try u.line(a, try fmt(a, "{s} sha256:{s}", .{ image, &u.hash(data) }));
    for (try u.list(doc, "manifests")) |entry| {
        const p = u.get(entry, "platform") orelse continue;
        try u.line(a, try fmt(a, "{s}/{s}", .{ u.field(p, "os") catch "unknown", u.field(p, "architecture") catch "unknown" }));
    }
}
pub fn run(cfg: Config, argv: []const Str) !void {
    const a = cfg.a;
    var args = u.Args{ .list = argv };
    const action = try args.next();
    var tags: std.ArrayList(Str) = .empty;
    var sources: std.ArrayList(Str) = .empty;
    var annotations = V{ .object = .empty };
    var raw = false;
    var dry = false;
    var template: ?Str = null;
    while (args.list.len != 0) {
        const arg = try args.next();
        const k = u.key(arg);
        if (u.is(k, "-t", "--tag")) {
            try tags.append(a, try args.value(arg));
        } else if (eq(u8, k, "--format")) {
            template = try args.value(arg);
        } else if (eq(u8, k, "--annotation")) {
            const pair = try args.value(arg);
            const key = u.key(pair);
            if (key.len == pair.len) return error.ExpectedValue;
            try u.put(a, &annotations, std.mem.cutPrefix(u8, key, "index:") orelse key, .{ .string = pair[key.len + 1 ..] });
        } else if (eq(u8, arg, "--raw")) {
            raw = true;
        } else if (eq(u8, arg, "--dry-run")) {
            dry = true;
        } else if (std.mem.startsWith(u8, arg, "-")) return error.InvalidOption else try sources.append(a, arg);
    }
    var manifests: std.ArrayList(V) = .empty;
    for (sources.items) |image| {
        const ref = try Ref.parse(a, image);
        const creds = try cfg.credentials(ref.server);
        const data = try request(cfg, ref.server, ref.path, creds, null);
        const doc = try u.parse(a, data);
        if (eq(u8, action, "inspect")) return inspect(a, image, data, doc, raw, template);
        if (u.get(doc, "manifests")) |entries| try manifests.appendSlice(a, try u.items(entries)) else try manifests.append(a, try descriptor(cfg, ref, creds, data, doc));
    }
    if (!eq(u8, action, "create") or manifests.items.len == 0 or (!dry and tags.items.len == 0)) return error.ExpectedIndex;
    const payload = try u.json(a, .{ .schemaVersion = 2, .mediaType = media, .manifests = manifests.items, .annotations = annotations });
    if (dry) return u.line(a, payload);
    for (tags.items) |tag| {
        const ref = try Ref.parse(a, tag);
        _ = try request(cfg, ref.server, ref.path, try cfg.credentials(ref.server), payload);
    }
}
test "bearer credentials stay bound to trusted authorities" {
    try std.testing.expectError(error.InvalidAuthority, tokenUrl(std.testing.allocator, "registry.gitlab.com", "Bearer realm=\"https://other.invalid/token\""));
}

test "registry bearer challenge preserves quoted pull and push scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const url = try tokenUrl(arena.allocator(), "registry-1.docker.io",
        \\Bearer realm="https://auth.docker.io/token", service="hub",scope="repository:user/image:pull,push"
    );
    try std.testing.expectEqualStrings("https://auth.docker.io/token?service=hub&scope=repository%3Auser%2Fimage%3Apull%2Cpush", url);
}
