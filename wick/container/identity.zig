// Docker Engine API v1.52 Config.User and OCI image-spec v1.1.0
// config.md User. Wick requires nonzero IDs and clears supplementary groups.
const std = @import("std");
const Str = []const u8;
const Io = std.Io;
const max = 127;
pub const fallback = "65534:65534";
pub const Ids = struct { uid: u32, gid: u32 };

pub const Stored = struct {
    bytes: [max]u8 = undefined,
    len: u8 = 0,

    pub fn save(self: *Stored, spec: Str) void {
        std.debug.assert(spec.len <= max);
        @memcpy(self.bytes[0..spec.len], spec);
        self.len = @intCast(spec.len);
    }

    pub fn get(self: *const Stored) Str {
        return if (self.len == 0) fallback else self.bytes[0..self.len];
    }
};

const Key = struct {
    text: Str,
    id: ?u32,

    fn parse(text: Str) !Key {
        if (text.len == 0 or text[0] == '-') return error.InvalidUser;
        var numeric = true;
        for (text) |ch| {
            if (std.ascii.isDigit(ch)) continue;
            if (!std.ascii.isAlphabetic(ch) and ch != '_' and ch != '-' and ch != '.')
                return error.InvalidUser;
            numeric = false;
        }
        if (std.mem.eql(u8, text, "root")) return error.RootIdentity;
        return .{ .text = text, .id = if (numeric) try number(text) else null };
    }
};

fn number(text: Str) !u32 {
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidUser;
    const id = std.fmt.parseInt(u32, text, 10) catch return error.InvalidUser;
    if (id == 0) return error.RootIdentity;
    if (id == std.math.maxInt(u32)) return error.InvalidUser;
    return id;
}

pub const Spec = struct {
    user: Key,
    group: ?Key,

    pub fn parse(text: Str) !Spec {
        if (text.len > max) return error.InvalidUser;
        var parts = std.mem.splitScalar(u8, text, ':');
        const user = try Key.parse(parts.next().?);
        const group = if (parts.next()) |part| try Key.parse(part) else null;
        if (parts.next() != null) return error.InvalidUser;
        return .{ .user = user, .group = group };
    }
};

// Read the image before any host mounts. An explicit numeric pair needs
// no account database. Never consult a service-controlled file on exec.
pub fn resolve(io: Io, root: Io.Dir, text: Str) !Ids {
    if (text.len == 0) return .{ .uid = 65534, .gid = 65534 };
    const spec = try Spec.parse(text);
    var storage: [65537]u8 = undefined;
    const user = spec.user;
    var uid = user.id;
    var gid: ?u32 = null;
    if (uid == null or spec.group == null) {
        const passwd = try read(io, root, "passwd", &storage);
        if (try lookup(passwd, user, spec.group == null)) |entry| {
            uid = entry.uid;
            gid = entry.gid;
        } else if (uid == null) return error.UnknownImageUser;
    }
    if (spec.group) |group| {
        gid = group.id orelse blk: {
            const groups = try read(io, root, "group", &storage);
            const entry = try lookup(groups, group, false) orelse return error.UnknownImageGroup;
            break :blk entry.uid;
        };
    }
    // An unlisted numeric UID must not silently inherit the launcher's GID 0.
    return .{ .uid = uid.?, .gid = gid orelse uid.? };
}

fn read(io: Io, root: Io.Dir, name: Str, storage: []u8) !Str {
    const etc = root.openDir(io, "etc", .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return "";
        return err;
    };
    defer etc.close(io);
    const file = etc.openFile(io, name, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return "";
        return err;
    };
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidAccountFile;
    const len = try file.readPositionalAll(io, storage, 0);
    if (len == storage.len) return error.AccountFileTooLarge;
    return storage[0..len];
}

const Record = struct { uid: u32, gid: ?u32 };

fn lookup(data: Str, key: Key, primary: bool) !?Record {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next().?;
        if (key.id == null and !std.mem.eql(u8, name, key.text)) continue;
        _ = fields.next() orelse return error.InvalidAccountFile;
        const raw = fields.next() orelse return error.InvalidAccountFile;
        if (key.id) |id| {
            if ((std.fmt.parseInt(u32, raw, 10) catch continue) != id) continue;
        }
        return .{
            .uid = try number(raw),
            .gid = if (primary) try number(fields.next() orelse return error.InvalidAccountFile) else null,
        };
    }
    return null;
}

test "image users resolve nonzero credentials with optional group override" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "etc", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/passwd", .data = "alias:x:0:1::/:\napp:x:123:456::/:\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/group", .data = "team:x:789:\nadmin:x:0:\n" });
    try t.expectEqual(Ids{ .uid = 123, .gid = 456 }, try resolve(t.io, tmp.dir, "app"));
    try t.expectEqual(Ids{ .uid = 123, .gid = 456 }, try resolve(t.io, tmp.dir, "123"));
    try t.expectEqual(Ids{ .uid = 123, .gid = 789 }, try resolve(t.io, tmp.dir, "app:team"));
    try t.expectEqual(Ids{ .uid = 999, .gid = 999 }, try resolve(t.io, tmp.dir, "999"));
    try t.expectError(error.UnknownImageUser, resolve(t.io, tmp.dir, "missing"));
    try t.expectError(error.UnknownImageGroup, resolve(t.io, tmp.dir, "123:missing"));
    for ([_]Str{ "0", "root", "00:1", "1:0", "alias", "123:admin" }) |bad|
        try t.expectError(error.RootIdentity, resolve(t.io, tmp.dir, bad));
    for ([_]Str{ "-1", "4294967295", ":", "1:", "1:2:3", "a/b", "a\x00b" }) |bad|
        try t.expectError(error.InvalidUser, Spec.parse(bad));
}
