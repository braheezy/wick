// Docker references shared by the Compose planner and image store.
// Keep validation independent of layer extraction and registry I/O.
const std = @import("std");
const Str = []const u8;
pub const Digest = [64]u8;

pub const Ref = struct {
    name: Str,
    tag: Str,

    // distribution/reference v0.6.0, normalize.go and regexp.go. Only Docker Hub
    // and the explicit GitLab.com registry are routable.
    pub fn parseName(raw: Str) !Ref {
        if (std.mem.findScalar(u8, raw, '@')) |at| {
            const tag = raw[at + 1 ..];
            _ = key(tag) catch return error.InvalidReference;
            const named = try parseTagged(raw[0..at]);
            return init(named.name, tag);
        }
        return parseTagged(raw);
    }

    // BuildKit registry exports do not enter the local image store. Accept
    // explicit DNS/IPv4 authorities with optional ports for those exports.
    // distribution/reference v0.6.0, regexp.go (domainAndPort, remoteName).
    pub fn buildTag(a: std.mem.Allocator, raw: Str, push: bool) !Str {
        if (parseName(raw)) |ref| {
            if (ref.pinned()) return error.InvalidBuildTag;
            return std.fmt.allocPrint(a, "{s}:{s}", .{ ref.name, ref.tag });
        } else |err| {
            if (!push) return err;
        }
        if (raw.len > 384 or std.mem.findScalar(u8, raw, '@') != null)
            return error.InvalidReference;
        const slash = std.mem.findScalar(u8, raw, '/') orelse return error.InvalidReference;
        const authority = raw[0..slash];
        const domain = std.mem.sliceTo(authority, ':');
        if (domain.len == 0) return error.InvalidReference;
        if (domain.len != authority.len) {
            const raw_port = authority[domain.len + 1 ..];
            for (raw_port) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidReference;
            const port = std.fmt.parseInt(u16, raw_port, 10) catch return error.InvalidReference;
            if (port == 0) return error.InvalidReference;
        } else if (std.mem.findScalar(u8, domain, '.') == null and
            !std.mem.eql(u8, domain, "localhost")) return error.InvalidReference;
        var labels = std.mem.splitScalar(u8, domain, '.');
        while (labels.next()) |part| {
            if (part.len == 0 or part.len > 63) return error.InvalidReference;
            if (!std.ascii.isAlphanumeric(part[0])) return error.InvalidReference;
            if (!std.ascii.isAlphanumeric(part[part.len - 1])) return error.InvalidReference;
            for (part) |ch| {
                if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-')
                    return error.InvalidReference;
            }
        }
        const remote = std.mem.sliceTo(raw[slash + 1 ..], ':');
        var parts = std.mem.splitScalar(u8, remote, '/');
        while (parts.next()) |part| try component(part);
        const name = raw[0 .. slash + 1 + remote.len];
        if (name.len > 255) return error.InvalidReference;
        const tag = if (name.len == raw.len) "latest" else raw[name.len + 1 ..];
        if (std.mem.findScalar(u8, tag, ':') != null) return error.InvalidReference;
        _ = try init("tag", tag);
        return std.fmt.allocPrint(a, "{s}:{s}", .{ name, tag });
    }

    fn parseTagged(raw: Str) !Ref {
        if (std.mem.findScalar(u8, raw, ':')) |at| {
            if (std.mem.findScalar(u8, raw[at + 1 ..], ':') != null) return error.InvalidReference;
            return init(raw[0..at], raw[at + 1 ..]);
        }
        return init(raw, "latest");
    }

    pub fn init(repository: Str, selector: Str) !Ref {
        var name = repository;
        for ([_]Str{ "docker.io/", "index.docker.io/" }) |hub| {
            if (std.mem.startsWith(u8, name, hub)) {
                name = name[hub.len..];
                if (std.mem.startsWith(u8, name, gitlab_prefix)) return error.InvalidReference;
                break;
            }
        }
        if (std.mem.startsWith(u8, name, "library/")) {
            name = name[8..];
            if (std.mem.findScalar(u8, name, '/') != null) return error.InvalidReference;
        }
        const ref = Ref{ .name = name, .tag = selector };
        try ref.validate();
        return ref;
    }

    const gitlab_prefix = "registry.gitlab.com/";
    pub fn gitlab(self: Ref) bool {
        return std.mem.startsWith(u8, self.name, gitlab_prefix);
    }

    pub fn remoteName(self: Ref) Str {
        return if (self.gitlab()) self.name[gitlab_prefix.len..] else self.name;
    }

    pub fn endpoint(self: Ref) Str {
        return if (self.gitlab()) "https://registry.gitlab.com/v2/" else "https://registry-1.docker.io/v2/";
    }

    pub fn validate(self: Ref) !void {
        if (self.name.len == 0 or self.name.len > 96) return error.InvalidReference;
        if (self.tag.len == 0 or self.tag.len > 96) return error.InvalidReference;
        if (self.pinned()) {
            _ = key(self.tag) catch return error.InvalidReference;
        } else {
            if (!std.ascii.isAlphanumeric(self.tag[0]) and self.tag[0] != '_') {
                return error.InvalidReference;
            }
            for (self.tag) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.')
                    return error.InvalidReference;
            }
        }
        if (self.gitlab()) {
            var parts = std.mem.splitScalar(u8, self.remoteName(), '/');
            try component(parts.first());
            try component(parts.next() orelse return error.InvalidReference);
            while (parts.next()) |part| try component(part);
            return;
        }
        if (std.mem.indexOfScalar(u8, self.name, '/')) |slash| {
            const namespace = self.name[0..slash];
            if (std.mem.indexOfScalar(u8, namespace, '.') != null or
                std.mem.eql(u8, namespace, "localhost") or std.mem.eql(u8, namespace, "library"))
            {
                return error.InvalidReference;
            }
            try component(namespace);
            try component(self.name[slash + 1 ..]);
        } else try component(self.name);
    }

    fn component(part: Str) !void {
        var i: usize = 0;
        while (true) {
            const start = i;
            while (i < part.len) : (i += 1) {
                if (!std.ascii.isLower(part[i]) and !std.ascii.isDigit(part[i])) break;
            }
            if (start == i) return error.InvalidReference;
            if (i == part.len) return;
            switch (part[i]) {
                '.' => i += 1,
                '_' => i += if (i + 1 < part.len and part[i + 1] == '_') @as(usize, 2) else 1,
                '-' => while (i < part.len and part[i] == '-') {
                    i += 1;
                },
                else => return error.InvalidReference,
            }
        }
    }

    pub fn prefix(self: Ref) Str {
        return if (std.mem.indexOfScalar(u8, self.name, '/') == null) "library/" else "";
    }

    pub fn pinned(self: Ref) bool {
        return std.mem.startsWith(u8, self.tag, "sha256:");
    }

    pub fn label(self: Ref, buf: []u8) !Str {
        return std.fmt.bufPrint(buf, "{s}{c}{s}", .{
            self.name,
            @as(u8, if (self.pinned()) '@' else ':'),
            self.tag,
        });
    }

    // Keep existing official-image paths. Neither escape byte is legal in a reference.
    pub fn path(self: Ref, buf: []u8) !Str {
        try self.validate();
        const bytes = try std.fmt.bufPrint(buf, "ref-{s}@{s}", .{ self.name, self.tag });
        for (bytes) |*c| switch (c.*) {
            '/' => c.* = '+',
            ':' => c.* = '=',
            else => {},
        };
        // APFS normally folds case. Encode the tag's uppercase positions
        // separately so dev and Dev can point at different manifests.
        var mask: [12]u8 = @splat(0);
        for (self.tag, 0..) |ch, i| {
            if (std.ascii.isUpper(ch)) mask[i / 8] |= @as(u8, 1) << @intCast(i % 8);
        }
        if (std.mem.allEqual(u8, &mask, 0)) return bytes;
        const suffix = try std.fmt.bufPrint(buf[bytes.len..], "~{s}", .{
            &std.fmt.bytesToHex(mask, .lower),
        });
        return buf[0 .. bytes.len + suffix.len];
    }
};

pub fn key(raw: Str) !Digest {
    if (raw.len != 71 or !std.mem.startsWith(u8, raw, "sha256:")) return error.InvalidDigest;
    for (raw[7..]) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidDigest;
    }
    return raw[7..71].*;
}

test "GitLab paths stay distinct from Hub refs and reject authority tricks" {
    const ref = try Ref.parseName("registry.gitlab.com/team/subgroup/project/app:dev");
    try std.testing.expectEqualStrings("team/subgroup/project/app", ref.remoteName());
    var label_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("registry.gitlab.com/team/subgroup/project/app:dev", try ref.label(&label_buf));
    for ([_]Str{ "registry.gitlab.com/team", "registry.gitlab.com/team//repo", "registry.gitlab.com/group/../app", "registry.gitlab.com.evil/team/app", "docker.io/registry.gitlab.com/team/app", "registry.gitlab.com/team/repo?x=1" }) |bad| {
        try std.testing.expectError(error.InvalidReference, Ref.parseName(bad));
    }
}

test "registry build tags allow private push destinations without expanding local refs" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const name = "127.0.0.1:5019/team/image";
    try t.expectEqualStrings(name ++ ":latest", try Ref.buildTag(arena, name, true));
    try t.expectError(error.InvalidReference, Ref.buildTag(arena, name, false));
    try t.expectEqualStrings("alpine:latest", try Ref.buildTag(arena, "docker.io/alpine", true));
    for ([_]Str{
        "example.org:0/a",        "example.org:+443/a",    "example.org:65536/a",
        "example.org/foo/../bar", "example.org/a:bad,tag", "example.org/a@sha256:bad",
        "example.org/a:",         "example.org/a//b",      "example.org:abc/a",
    }) |bad| {
        try t.expectError(error.InvalidReference, Ref.buildTag(arena, bad, true));
    }
}
