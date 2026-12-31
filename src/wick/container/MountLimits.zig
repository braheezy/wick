// Engine v1.52 HostConfig.StorageOpt, ShmSize and Tmpfs. Linux 6.12.121
// Documentation/filesystems/tmpfs.rst. Never forward raw mount arguments.
const std = @import("std");
const Self = @This();
const Str = []const u8;
const memory = @import("Limits.zig").memory;
pub const shm_max = 64 << 20;
pub const tmp_max = 16 << 20;
pub const upper_max = 64 << 20;
entries: [limit]?Entry = @splat(null),
count: u8 = 0,
upper: ?u32 = null,
shm: u32 = shm_max,
tmp: u32 = tmp_max,
mode: u16 = 0o1777,

// Engine v1.52 exposes bytes. Linux 6.12.121 mm/shmem.c charges
// whole pages for size=. Preserve the request until building guest records.
pub fn requested(bytes: u64, maximum: u32) !u32 {
    if (bytes == 0 or bytes > maximum) return error.UnsupportedMemoryMountSize;
    return @intCast(bytes);
}

fn allocation(bytes: u32, maximum: u32) !u32 {
    const size = try requested(bytes, maximum);
    return std.mem.alignForward(u32, size, 4096);
}

pub fn sharedAllocation(self: *const Self) !u32 {
    return allocation(self.shm, shm_max);
}

pub fn forGuest(self: *const Self) !Self {
    var result = self.*;
    result.shm = try self.sharedAllocation();
    result.tmp = try allocation(self.tmp, tmp_max);
    if (self.upper) |bytes| result.upper = try allocation(bytes, upper_max);
    for (&result.entries) |*slot| {
        if (slot.*) |*entry| entry.size = try allocation(entry.size, tmp_max);
    }
    try result.validate();
    return result;
}

pub fn bounded(bytes: u64, maximum: u32) !u32 {
    if (bytes < 4096 or bytes > maximum or bytes % 4096 != 0) return error.UnsupportedMemoryMountSize;
    return @intCast(bytes);
}

pub fn validate(self: *const Self) !void {
    try self.validateEntries();
    if (self.upper) |size| _ = try bounded(size, upper_max);
    _ = try bounded(self.shm, shm_max);
    _ = try bounded(self.tmp, tmp_max);
    if (self.mode > 0o1777) return error.UnsupportedTmpfs;
}

pub fn storage(value: std.json.Value) !u32 {
    if (value != .object or value.object.count() != 1) return error.UnsupportedStorageOption;
    const size = value.object.get("size") orelse return error.UnsupportedStorageOption;
    if (size != .string) return error.UnsupportedStorageOption;
    return requested(try memory(size.string), upper_max);
}

const Option = enum { size, mode, uid, gid, ro, rw, nodev, nosuid, noexec };

fn number(raw: Str, base: u8) !u32 {
    if (raw.len == 0) return error.UnsupportedTmpfs;
    for (raw) |c| if (c < '0' or c - '0' >= base) return error.UnsupportedTmpfs;
    const value = std.fmt.parseInt(u32, raw, base) catch return error.UnsupportedTmpfs;
    if (value == std.math.maxInt(u32)) return error.UnsupportedTmpfs;
    return value;
}

fn parseOptions(entry: *Entry, raw: Str) !void {
    if (raw.len == 0) return;
    var seen: std.EnumSet(Option) = .empty;
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |part| {
        const pair = std.mem.cutScalar(u8, part, '=');
        const key = std.meta.stringToEnum(Option, if (pair) |kv| kv[0] else part) orelse return error.UnsupportedTmpfs;
        const unique: Option = if (key == .rw) .ro else key;
        if (seen.contains(unique)) return error.UnsupportedTmpfs;
        seen.insert(unique);
        if (pair) |kv| switch (key) {
            .size => entry.size = try requested(try memory(kv[1]), tmp_max),
            .mode => {
                const bits = try number(kv[1], 8);
                if (kv[1].len > 5 or bits > 0o1777) return error.UnsupportedTmpfs;
                entry.mode = @intCast(bits);
            },
            .uid => entry.uid = try number(kv[1], 10),
            .gid => entry.gid = try number(kv[1], 10),
            else => return error.UnsupportedTmpfs,
        } else switch (key) {
            .ro => entry.read_only = true,
            .rw, .nodev, .nosuid, .noexec => {},
            else => return error.UnsupportedTmpfs,
        }
    }
}

pub fn options(self: Self, buffer: *[48]u8) !Str {
    if (self.tmp == tmp_max and self.mode == 0o1777) return "";
    return std.fmt.bufPrint(buffer, "size={d},mode={o}", .{ self.tmp, self.mode });
}

pub fn enabled(self: Self) bool {
    return self.count != 0 or self.upper != null or self.shm != shm_max or self.tmp != tmp_max or self.mode != 0o1777;
}

test "mount caps reject unlimited, duplicate and unsafe mount options" {
    const t = std.testing;
    for ([_]Str{ "size=0", "size=17m", "mode=4777", "mode=888", "size=4m,size=1m", "exec", "mode=700,dev", "uid=-1", "gid=4294967295", "uid=4,uid=3", "ro,rw", "ro=yes", "suid" }) |raw| {
        var value: Self = .{};
        if (value.add("/tmp", raw)) |_| return error.BadOptionAccepted else |_| {}
    }
    var value: Self = .{};
    try value.add("/tmp", "mode=0700,size=4m");
    try value.finish();
    var buffer: [48]u8 = undefined;
    try t.expectEqualStrings("size=4194304,mode=700", try value.options(&buffer));
}

// Keep paths inline. Detached containers outlive the JSON request, and
// launch records are copied between slots. Null entries cost no path bytes.
pub const limit = 4;
pub const Entry = struct {
    bytes: [128]u8 = @splat(0),
    len: u8,
    size: u32,
    mode: u16,
    uid: u32 = 0,
    gid: u32 = 0,
    read_only: bool = false,

    fn extended(self: *const Entry) bool {
        return self.uid != 0 or self.gid != 0 or self.read_only;
    }

    pub fn path(self: *const Entry) Str {
        return self.bytes[0..self.len];
    }
};

pub fn target(path: Str) !void {
    try @import("mount.zig").Named.validateTarget(path);
    if (path.len > 128) return error.InvalidVolumeTarget;
    // /run is also common scratch storage. Admit it only in the
    // absence of active secret and control mounts (checked at launch).
    if (std.mem.eql(u8, path, "/run")) return;
    for ([_]Str{ "/dev", "/sys", "/proc", "/etc", "/run/secrets", "/run/docker.sock", "/var/run/docker.sock" }) |reserved| {
        if (@import("ConfigFile.zig").overlap(path, reserved)) return error.UnsupportedTmpfs;
    }
}

pub fn add(self: *Self, destination: Str, raw: Str) !void {
    try target(destination);
    if (self.count >= limit) return error.TooManyMounts;
    var entry = Entry{ .len = @intCast(destination.len), .size = 0, .mode = 0o1777 };
    try parseOptions(&entry, raw);
    @memcpy(entry.bytes[0..destination.len], destination);
    self.entries[self.count] = entry;
    self.count += 1;
}

// Unspecified sizes share the remaining whole pages. Never pass zero
// to Linux, where it removes the size limit.
pub fn finish(self: *Self) !void {
    var remaining: u32 = tmp_max;
    var defaults: u32 = 0;
    if (self.count > limit) return error.TooManyMounts;
    for (self.entries[0..self.count]) |item| {
        const entry = item orelse return error.UnsupportedTmpfs;
        if (entry.size == 0) {
            defaults += 1;
            continue;
        }
        const charge = try allocation(entry.size, tmp_max);
        if (charge > remaining) return error.UnsupportedMemoryMountSize;
        remaining -= charge;
    }
    if (defaults != 0) {
        const share = remaining / defaults / 4096 * 4096;
        for (self.entries[0..self.count]) |*item| {
            if (item.*.?.size == 0) item.*.?.size = share;
        }
    }
    _ = try self.forGuest();
    // Keep the original /tmp launch record compatible with older guests.
    if (self.count == 1 and !self.entries[0].?.extended() and std.mem.eql(u8, self.entries[0].?.path(), "/tmp")) {
        self.tmp = self.entries[0].?.size;
        self.mode = self.entries[0].?.mode;
        self.entries[0] = null;
        self.count = 0;
    }
}

fn validateEntries(self: *const Self) !void {
    if (self.count > limit) return error.TooManyMounts;
    var remaining: u32 = tmp_max;
    for (&self.entries, 0..) |*item, index| {
        if ((item.* != null) != (index < self.count)) return error.UnsupportedTmpfs;
        const entry = &(item.* orelse continue);
        if (entry.len > entry.bytes.len or entry.mode > 0o1777) return error.UnsupportedTmpfs;
        if (entry.uid == std.math.maxInt(u32) or entry.gid == std.math.maxInt(u32)) return error.UnsupportedTmpfs;
        try target(entry.path());
        remaining -= try bounded(entry.size, remaining);
        for (self.entries[0..index]) |*previous| {
            if (@import("ConfigFile.zig").overlap(previous.*.?.path(), entry.path())) return error.ConflictingMounts;
        }
    }
}

pub fn conflicts(self: *const Self, path: Str) bool {
    const overlap = @import("ConfigFile.zig").overlap;
    if (self.count == 0) return overlap(path, "/tmp");
    for (self.entries[0..self.count]) |*item| {
        const destination = item.*.?.path();
        if (overlap(path, destination)) return true;
        // Alpine and other images may redirect /var/run to /run.
        if (std.mem.eql(u8, path, "/var/run/docker.sock") and overlap("/run/docker.sock", destination)) return true;
    }
    return false;
}

pub const Wire = struct {
    limits: *const Self,

    pub fn jsonStringify(self: Wire, writer: *std.json.Stringify) !void {
        const limits = self.limits;
        var buf: [48]u8 = undefined;
        try writer.beginObject();
        if (limits.count == 0) {
            try writer.objectField("/tmp");
            try writer.write(limits.options(&buf) catch return error.WriteFailed);
        }
        for (limits.entries[0..limits.count]) |*item| {
            const entry = &item.*.?;
            try writer.objectField(entry.path());
            if (entry.extended()) {
                var extended_buf: [80]u8 = undefined;
                const raw = std.fmt.bufPrint(&extended_buf, "size={d},mode={o},uid={d},gid={d}{s}", .{
                    entry.size, entry.mode, entry.uid, entry.gid, if (entry.read_only) ",ro" else "",
                }) catch return error.WriteFailed;
                try writer.write(raw);
                continue;
            }
            const values = Self{ .tmp = entry.size, .mode = entry.mode };
            try writer.write(values.options(&buf) catch return error.WriteFailed);
        }
        try writer.endObject();
    }
};

test "scratch mounts share pages and reject malformed launch records" {
    const t = std.testing;
    var limits: Self = .{};
    try limits.add("/run", "mode=0755");
    try limits.add("/tmp", "size=4m");
    try limits.add("/var/cache/app", "");
    try limits.finish();
    try t.expectEqual(6 << 20, limits.entries[0].?.size);
    try t.expectEqual(6 << 20, limits.entries[2].?.size);
    try t.expect(limits.conflicts("/var/run/docker.sock"));
    try t.expect(limits.conflicts("/run/secrets"));
    try t.expect(!limits.conflicts("/runtime"));
    try t.expect(limits.conflicts("/var/cache"));
    limits.entries[1].?.len = 255;
    try t.expectError(error.UnsupportedTmpfs, limits.validate());
    limits.count = 255;
    try t.expectError(error.TooManyMounts, limits.validate());
}

test "scratch mounts reject overlap, traversal and aggregate overcommit" {
    const t = std.testing;
    var limits: Self = .{};
    try t.expectError(error.InvalidVolumeTarget, limits.add("/a/../b", ""));
    try t.expectError(error.UnsupportedTmpfs, limits.add("/dev/shm", ""));
    try limits.add("/cache", "size=10m");
    try limits.add("/cache/log", "size=2m");
    try t.expectError(error.ConflictingMounts, limits.finish());
    limits = .{};
    try limits.add("/a", "size=16m");
    try limits.add("/b", "");
    try t.expectError(error.UnsupportedMemoryMountSize, limits.finish());
}

test "single tmp retains ownership and read-only flags through the Engine map" {
    const t = std.testing;
    var limits: Self = .{};
    try limits.add("/tmp", "ro,uid=123,gid=456,noexec,nosuid,nodev");
    try limits.finish();
    try t.expectEqual(1, limits.count);
    const json = try std.json.Stringify.valueAlloc(t.allocator, Wire{ .limits = &limits }, .{});
    defer t.allocator.free(json);
    try t.expectEqualStrings("{\"/tmp\":\"size=16777216,mode=1777,uid=123,gid=456,ro\"}", json);
    limits.entries[0].?.gid = std.math.maxInt(u32);
    try t.expectError(error.UnsupportedTmpfs, limits.validate());
}

test "byte requests survive inspection and round independently for guest pages" {
    const t = std.testing;
    var limits = Self{ .shm = 1, .upper = upper_max - 1 };
    try limits.add("/a", "size=4097");
    try limits.add("/b", "size=1");
    try limits.add("/c", "");
    try limits.finish();
    try t.expectEqual(tmp_max - 12288, limits.entries[2].?.size);
    const guest = try limits.forGuest();
    try t.expectEqual(upper_max, guest.upper.?);
    try t.expectEqual(4096, guest.shm);
    try t.expectEqual(8192, guest.entries[0].?.size);
    try t.expectEqual(4096, guest.entries[1].?.size);
    try t.expectEqual(1, limits.shm);
    try t.expectEqual(4097, limits.entries[0].?.size);
    try t.expectError(error.UnsupportedMemoryMountSize, limits.validate());
    limits = .{};
    try limits.add("/a", "size=16777215");
    try limits.add("/b", "size=1");
    try t.expectError(error.UnsupportedMemoryMountSize, limits.finish());
    limits = .{};
    try limits.add("/tmp", "size=1");
    try limits.finish();
    try t.expectEqual(1, limits.tmp);
    try t.expectEqual(4096, (try limits.forGuest()).tmp);
}
