// Docker Engine API v1.52 Config.User and OCI image-spec v1.1.0
// config.md User. Supplementary groups require explicit HostConfig.GroupAdd grants.
const std = @import("std");
const Str = []const u8;
const Io = std.Io;
const max = 127;
pub const fallback = "65534:65534";
pub const Ids = struct { uid: u32, gid: u32, supplementary: GroupIds = .{} };

pub const groups_max = 16;
pub const GroupIds = struct {
    entries: [groups_max]u32 = @splat(0),
    count: u8 = 0,
};

pub const GroupNames = struct {
    bytes: [1024]u8 = @splat(0),
    len: u16 = 0,
    count: u8 = 0,

    pub fn add(self: *GroupNames, name: Str) !void {
        if (self.count == groups_max or name.len > max or name.len + 1 > self.bytes.len - self.len)
            return error.TooManyGroups;
        _ = try Key.parse(name);
        var names = std.mem.tokenizeScalar(u8, self.bytes[0..self.len], 0);
        while (names.next()) |previous| {
            if (std.mem.eql(u8, previous, name)) return error.DuplicateGroup;
        }
        @memcpy(self.bytes[self.len..][0..name.len], name);
        self.len += @intCast(name.len + 1);
        self.count += 1;
    }

    pub fn parse(items: []const Str) !GroupNames {
        var names: GroupNames = .{};
        for (items) |name| try names.add(name);
        return names;
    }

    pub fn jsonStringify(self: GroupNames, writer: *std.json.Stringify) !void {
        try writer.beginArray();
        var names = std.mem.tokenizeScalar(u8, self.bytes[0..self.len], 0);
        while (names.next()) |name| try writer.write(name);
        try writer.endArray();
    }
};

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
        const group = if (parts.next()) |part| try explicitKey(part) else null;
        if (parts.next() != null) return error.InvalidUser;
        return .{ .user = user, .group = group };
    }
};

// Read the image before any host mounts. An explicit numeric pair needs
// no account database. Never consult a service-controlled file on exec.
pub fn resolve(io: Io, root: Io.Dir, text: Str) !Ids {
    if (text.len == 0) return .{ .uid = 65534, .gid = 65534 };
    var accounts: Accounts = undefined;
    accounts.capture(io, root);
    return accounts.service(text, false);
}

fn read(io: Io, root: Io.Dir, name: Str, storage: []u8) !Str {
    const etc = root.openDir(io, "etc", .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return "";
        return err;
    };
    defer etc.close(io);
    // No image process has run yet. Reject special files before opening a FIFO.
    const stat = etc.statFile(io, name, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return "";
        return err;
    };
    if (stat.kind != .file) return error.InvalidAccountFile;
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

fn primaryGroup(raw: Str, shared_pid: bool) !u32 {
    if (!std.mem.eql(u8, raw, "0")) return number(raw);
    if (shared_pid) return error.SharedPidIdentity;
    return 0;
}

fn lookup(data: Str, key: Key, primary: bool, shared_pid: bool) !?Record {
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
            .gid = if (primary) try primaryGroup(fields.next() orelse return error.InvalidAccountFile, shared_pid) else null,
        };
    }
    return null;
}

// Docker Engine v1.52 ExecConfig.User. Zero must be requested explicitly.
// UID zero and named aliases for group zero still require explicit selection.
pub fn execSpec(text: Str) !Spec {
    if (text.len > max) return error.InvalidUser;
    var parts = std.mem.splitScalar(u8, text, ':');
    const user = try explicitKey(parts.first());
    const group = if (parts.next()) |part| try explicitKey(part) else null;
    if (parts.next() != null) return error.InvalidUser;
    return .{ .user = user, .group = group };
}

fn explicitKey(text: Str) !Key {
    if (std.mem.eql(u8, text, "root") or std.mem.eql(u8, text, "0"))
        return .{ .text = text, .id = 0 };
    return Key.parse(text);
}

pub fn validateService(text: Str, shared_pid: bool) !void {
    if (text.len == 0) return;
    const spec = try Spec.parse(text);
    if (shared_pid and requiresPrivatePid(spec)) return error.SharedPidIdentity;
}

pub fn requiresPrivatePid(spec: Spec) bool {
    if (spec.user.id == 0) return true;
    return if (spec.group) |group| group.id == 0 else false;
}

// Anonymous launch-record pages are shared with the supervisor. Only the
// actual bytes read are touched. Never reopen a service-controlled database.
const Database = struct {
    bytes: [65537]u8,
    len: ?usize,

    fn capture(self: *Database, io: Io, root: Io.Dir, name: Str) void {
        const data = read(io, root, name, &self.bytes) catch {
            self.len = null;
            return;
        };
        self.len = data.len;
    }

    fn dataSlice(self: *const Database) !Str {
        return self.bytes[0 .. self.len orelse return error.InvalidAccountFile];
    }
};

pub const Accounts = struct {
    passwd: Database,
    groups: Database,

    pub fn capture(self: *Accounts, io: Io, root: Io.Dir) void {
        self.passwd.capture(io, root, "passwd");
        self.groups.capture(io, root, "group");
    }

    // Resolve once from the bounded image snapshot. Neither a service
    // nor a later exec can redirect group lookups by replacing /etc/group.
    pub fn supplementary(self: *const Accounts, names: []const Str) !GroupIds {
        _ = try GroupNames.parse(names);
        var result: GroupIds = .{};
        for (names) |name| {
            const key = try Key.parse(name);
            const gid = key.id orelse blk: {
                const entry = try lookup(try self.groups.dataSlice(), key, false, true) orelse return error.UnknownImageGroup;
                break :blk entry.uid;
            };
            if (std.mem.indexOfScalar(u32, result.entries[0..result.count], gid) != null) continue;
            result.entries[result.count] = gid;
            result.count += 1;
        }
        return result;
    }

    pub fn service(self: *const Accounts, text: Str, shared_pid: bool) !Ids {
        if (text.len == 0) return .{ .uid = 65534, .gid = 65534 };
        const spec = try Spec.parse(text);
        if (shared_pid and requiresPrivatePid(spec)) return error.SharedPidIdentity;
        return self.lookupIds(spec, shared_pid);
    }

    pub fn exec(self: *const Accounts, text: Str, shared_pid: bool) !Ids {
        const spec = try execSpec(text);
        if (shared_pid and requiresPrivatePid(spec)) return error.SharedPidIdentity;
        return self.lookupIds(spec, shared_pid);
    }

    fn lookupIds(self: *const Accounts, spec: Spec, shared_pid: bool) !Ids {
        var uid = spec.user.id;
        var gid: ?u32 = null;
        if (uid == 0) {
            gid = 0;
        } else if (uid == null or spec.group == null) {
            const data = try self.passwd.dataSlice();
            if (try lookup(data, spec.user, spec.group == null, shared_pid)) |entry| {
                uid = entry.uid;
                gid = entry.gid;
            } else if (uid == null) return error.UnknownImageUser;
        }
        if (spec.group) |group| {
            gid = group.id orelse blk: {
                const entry = try lookup(try self.groups.dataSlice(), group, false, shared_pid) orelse
                    return error.UnknownImageGroup;
                break :blk entry.uid;
            };
        }
        return .{ .uid = uid.?, .gid = gid orelse uid.? };
    }
};

test "image users resolve nonzero credentials with optional group override" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "etc", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/passwd", .data = "alias:x:0:1::/:\napp:x:123:456::/:\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/group", .data = "team:x:789:\nadmin:x:0:\n" });
    var accounts: Accounts = undefined;
    accounts.capture(t.io, tmp.dir);
    const extra = try accounts.supplementary(&.{ "team", "789", "456" });
    try t.expectEqualSlices(u32, &.{ 789, 456 }, extra.entries[0..extra.count]);
    try t.expectError(error.RootIdentity, accounts.supplementary(&.{"admin"}));
    try t.expectError(error.UnknownImageGroup, accounts.supplementary(&.{"missing"}));
    try t.expectError(error.DuplicateGroup, accounts.supplementary(&.{ "team", "team" }));
    try t.expectEqual(Ids{ .uid = 123, .gid = 456 }, try resolve(t.io, tmp.dir, "app"));
    try t.expectEqual(Ids{ .uid = 123, .gid = 456 }, try resolve(t.io, tmp.dir, "123"));
    try t.expectEqual(Ids{ .uid = 123, .gid = 789 }, try resolve(t.io, tmp.dir, "app:team"));
    try t.expectEqual(Ids{ .uid = 999, .gid = 999 }, try resolve(t.io, tmp.dir, "999"));
    try t.expectError(error.UnknownImageUser, resolve(t.io, tmp.dir, "missing"));
    try t.expectError(error.UnknownImageGroup, resolve(t.io, tmp.dir, "123:missing"));
    for ([_]Str{ "0", "root", "00:1", "alias", "123:admin" }) |bad|
        try t.expectError(error.RootIdentity, resolve(t.io, tmp.dir, bad));
    for ([_]Str{ "-1", "4294967295", ":", "1:", "1:2:3", "a/b", "a\x00b" }) |bad|
        try t.expectError(error.InvalidUser, Spec.parse(bad));
}

test "private services can explicitly select group zero while keeping a nonzero uid" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "1000:0", "1000:root" }) |text| {
        try validateService(text, false);
        try t.expectEqual(Ids{ .uid = 1000, .gid = 0 }, try resolve(t.io, tmp.dir, text));
        try t.expectError(error.SharedPidIdentity, validateService(text, true));
    }
    try t.expectError(error.RootIdentity, validateService("0:1000", false));
}

test "primary group zero does not confer uid zero and requires private PID" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "etc", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/passwd", .data = "app:x:5050:0::/:\n" });
    var accounts: Accounts = undefined;
    accounts.capture(t.io, tmp.dir);
    const ids = Ids{ .uid = 5050, .gid = 0 };
    for ([_]Str{ "5050", "app" }) |text| {
        try t.expectEqual(ids, try accounts.service(text, false));
        try t.expectEqual(ids, try accounts.exec(text, false));
        try t.expectError(error.SharedPidIdentity, accounts.service(text, true));
        try t.expectError(error.SharedPidIdentity, accounts.exec(text, true));
    }
    try t.expectEqual(Ids{ .uid = 5050, .gid = 42 }, try accounts.service("app:42", true));
}

test "only explicit private exec requests may select uid zero" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "etc", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/passwd", .data = "alias:x:0:1::/:\napp:x:123:456::/:\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/group", .data = "team:x:789:\nadmin:x:0:\n" });
    var accounts: Accounts = undefined;
    accounts.capture(t.io, tmp.dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "etc/passwd", .data = "app:x:1:1::/:\n" });
    try t.expectEqual(Ids{ .uid = 123, .gid = 456 }, try accounts.exec("app", true));
    try t.expectEqual(Ids{ .uid = 0, .gid = 789 }, try accounts.exec("root:team", false));
    try t.expectEqual(Ids{ .uid = 123, .gid = 0 }, try accounts.exec("app:0", false));
    for ([_]Str{ "root", "root:root", "0", "0:0" }) |text| {
        try t.expectEqual(Ids{ .uid = 0, .gid = 0 }, try accounts.exec(text, false));
        try t.expectError(error.RootIdentity, accounts.service(text, false));
    }
    for ([_]Str{ "root", "0:123", "app:root", "1:0" }) |text|
        try t.expectError(error.SharedPidIdentity, accounts.exec(text, true));
    for ([_]Str{ "alias", "123:admin" }) |text|
        try t.expectError(error.RootIdentity, accounts.exec(text, false));
    for ([_]Str{ "", ":1", "root:", "1:2:3", "root\x00", "-1" }) |bad|
        try t.expectError(error.InvalidUser, execSpec(bad));
}
