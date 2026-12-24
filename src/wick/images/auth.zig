// Docker Engine API v1.52 ImageCreate, X-Registry-Auth. The client resolves
// Docker config and credential helpers. The engine never executes a helper.
const std = @import("std");
const Ref = @import("reference.zig").Ref;
const Str = []const u8;
const wipe = @import("../container/runtime_secrets.zig").wipe;
const Config = struct {
    username: Str = "",
    password: Str = "",
    serveraddress: Str = "",
    identitytoken: Str = "",
    registrytoken: Str = "",
    auth: Str = "",
};

pub const basic_max = 6144;

pub fn basic(ref: Ref, encoded: Str, out: *[basic_max]u8) !Str {
    if (encoded.len == 0) return "";
    if (encoded.len > 8192) return error.AuthTooLarge;
    var scratch: [16384]u8 = undefined;
    defer wipe(&scratch);
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fixed.allocator();
    const decoder = if (encoded.len % 4 == 0) std.base64.url_safe.Decoder else std.base64.url_safe_no_pad.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(bytes, encoded);
    const cfg = try std.json.parseFromSliceLeaky(Config, a, bytes, .{ .ignore_unknown_fields = true });
    if (cfg.identitytoken.len != 0 or cfg.registrytoken.len != 0 or cfg.auth.len != 0) return error.UnsupportedAuth;
    if (cfg.username.len == 0 and cfg.password.len == 0) return "";
    if (cfg.username.len == 0 or cfg.password.len == 0 or std.mem.findScalar(u8, cfg.username, ':') != null) return error.InvalidAuth;
    if (!matches(ref, cfg.serveraddress)) return error.WrongRegistry;
    const raw = try std.fmt.allocPrint(a, "{s}:{s}", .{ cfg.username, cfg.password });
    const encoder = std.base64.standard.Encoder;
    if (encoder.calcSize(raw.len) > out.len - 6) return error.AuthTooLarge;
    @memcpy(out[0..6], "Basic ");
    const result = encoder.encode(out[6..], raw);
    return out[0 .. 6 + result.len];
}

fn matches(ref: Ref, address: Str) bool {
    if (ref.gitlab()) return std.mem.eql(u8, address, "registry.gitlab.com");
    for ([_]Str{ "https://index.docker.io/v1/", "docker.io", "index.docker.io", "registry-1.docker.io" }) |hub| {
        if (std.mem.eql(u8, address, hub)) return true;
    }
    return false;
}

test "Docker auth is bound to the registry and never accepts a custom endpoint" {
    const git = try Ref.parseName("registry.gitlab.com/group/team/project/app:ci");
    const hub = try Ref.parseName("team/app");
    const json =
        \\{"username":"user","password":"pass","serveraddress":"registry.gitlab.com"}
    ;
    var buffer: [256]u8 = undefined;
    var out: [basic_max]u8 = undefined;
    const encoded = std.base64.url_safe.Encoder.encode(&buffer, json);
    try std.testing.expectEqualStrings("Basic dXNlcjpwYXNz", try basic(git, encoded, &out));
    try std.testing.expectError(error.WrongRegistry, basic(hub, encoded, &out));
    try std.testing.expectEqualStrings("", try basic(hub, "e30=", &out));
    try std.testing.expectError(error.InvalidCharacter, basic(git, "!!!!", &out));
}
