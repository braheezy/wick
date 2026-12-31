// Docker Engine API v1.52 HostConfig.CapAdd and CapDrop. Linux 6.12.121
// include/uapi/linux/capability.h. Only explicitly reviewed bits cross
// the private launch boundary. No implicit expansion of ALL.
const std = @import("std");
const linux = std.os.linux;
const Str = []const u8;
const Set = @This();
const names = [_]Str{ "NET_ADMIN", "NET_BIND_SERVICE", "SYS_NICE", "SYS_TIME" };
pub const supported_count = names.len;
pub const supported = blk: {
    var result: u32 = 0;
    for (names) |name| result |= bit(name);
    break :blk result;
};

mask: u32 = 0,

fn bit(comptime name: Str) u32 {
    return @as(u32, 1) << @field(linux.CAP, name);
}

pub fn add(self: *Set, raw: Str) !void {
    const value = if (std.ascii.startsWithIgnoreCase(raw, "CAP_")) raw[4..] else raw;
    inline for (names) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) {
            self.mask |= bit(name);
            return;
        }
    }
    return error.UnsupportedCapability;
}

pub fn parse(items: []const Str) !Set {
    if (items.len > 64) return error.TooManyCapabilities;
    var result = Set{};
    for (items) |item| try result.add(item);
    return result;
}

pub fn values(self: Set, buffer: *[supported_count]Str) []const Str {
    std.debug.assert(self.mask & ~supported == 0);
    var count: usize = 0;
    inline for (names) |name| {
        if (self.mask & bit(name) != 0) {
            buffer[count] = name;
            count += 1;
        }
    }
    return buffer[0..count];
}

pub fn jsonStringify(self: Set, writer: *std.json.Stringify) !void {
    var buffer: [supported_count]Str = undefined;
    try writer.write(self.values(&buffer));
}

test "additions normalize aliases, deduplicate and reject unreviewed capabilities" {
    const t = std.testing;
    const set = try parse(&.{ "cap_net_admin", "NET_ADMIN", "sys_nice", "SYS_TIME" });
    try t.expectEqual(@as(u32, 0x02801000), set.mask);
    const json = try std.json.Stringify.valueAlloc(t.allocator, set, .{});
    defer t.allocator.free(json);
    try t.expectEqualStrings("[\"NET_ADMIN\",\"SYS_NICE\",\"SYS_TIME\"]", json);
    for ([_]Str{ "ALL", "SYS_ADMIN", "CAP_CAP_NET_ADMIN", "12", "" }) |name| try t.expectError(error.UnsupportedCapability, parse(&.{name}));
}

// Linux 6.12.121 include/uapi/linux/capability.h. Every Linux capability
// may be removed. No name in this table authorizes adding a capability.
pub const Drops = struct {
    all: bool = false,
    named: u64 = 0,

    const labels = [_]Str{
        "CHOWN",              "DAC_OVERRIDE",   "DAC_READ_SEARCH", "FOWNER",     "FSETID",
        "KILL",               "SETGID",         "SETUID",          "SETPCAP",    "LINUX_IMMUTABLE",
        "NET_BIND_SERVICE",   "NET_BROADCAST",  "NET_ADMIN",       "NET_RAW",    "IPC_LOCK",
        "IPC_OWNER",          "SYS_MODULE",     "SYS_RAWIO",       "SYS_CHROOT", "SYS_PTRACE",
        "SYS_PACCT",          "SYS_ADMIN",      "SYS_BOOT",        "SYS_NICE",   "SYS_RESOURCE",
        "SYS_TIME",           "SYS_TTY_CONFIG", "MKNOD",           "LEASE",      "AUDIT_WRITE",
        "AUDIT_CONTROL",      "SETFCAP",        "MAC_OVERRIDE",    "MAC_ADMIN",  "SYSLOG",
        "WAKE_ALARM",         "BLOCK_SUSPEND",  "AUDIT_READ",      "PERFMON",    "BPF",
        "CHECKPOINT_RESTORE",
    };
    pub const Buffer = [labels.len + 1]Str;
    comptime {
        std.debug.assert(labels.len == linux.CAP.LAST_CAP + 1);
        for (labels, 0..) |name, index| std.debug.assert(@field(linux.CAP, name) == index);
    }

    pub fn add(self: *Drops, raw: Str) !void {
        if (std.ascii.eqlIgnoreCase(raw, "ALL")) {
            self.all = true;
            return;
        }
        const value = if (std.ascii.startsWithIgnoreCase(raw, "CAP_")) raw[4..] else raw;
        for (labels, 0..) |name, index| {
            if (!std.ascii.eqlIgnoreCase(value, name)) continue;
            self.named |= @as(u64, 1) << @intCast(index);
            return;
        }
        return error.UnsupportedCapabilityDrop;
    }

    pub fn parse(items: []const Str) !Drops {
        if (items.len > 64) return error.TooManyCapabilities;
        var result = Drops{};
        for (items) |item| try result.add(item);
        return result;
    }

    pub fn empty(self: Drops) bool {
        return !self.all and self.named == 0;
    }

    // Guest grants are confined to the low word. The launcher always
    // clears every higher bit, including named drops such as BPF.
    pub fn low(self: Drops) u32 {
        return @truncate(self.named);
    }

    pub fn values(self: Drops, buffer: *Buffer) []const Str {
        var count: usize = 0;
        if (self.all) {
            buffer[0] = "ALL";
            count = 1;
        }
        var bits = self.named;
        while (bits != 0) : (bits &= bits - 1) {
            buffer[count] = labels[@ctz(bits)];
            count += 1;
        }
        return buffer[0..count];
    }

    pub fn jsonStringify(self: Drops, writer: *std.json.Stringify) !void {
        var buffer: Buffer = @splat("");
        try writer.write(self.values(&buffer));
    }
};

test "named drops are independent of reviewed additions and include both capability words" {
    const t = std.testing;
    const drops = try Drops.parse(&.{ "cap_setfcap", "CHOWN", "chown", "bpf", "ALL", "checkpoint_restore" });
    try t.expectEqual(0x80000001, drops.low());
    const json = try std.json.Stringify.valueAlloc(t.allocator, drops, .{});
    defer t.allocator.free(json);
    try t.expectEqualStrings("[\"ALL\",\"CHOWN\",\"SETFCAP\",\"BPF\",\"CHECKPOINT_RESTORE\"]", json);
    for ([_]Str{ "CAP_ALL", "CAP_CAP_SYS_ADMIN", "41", "LAST_CAP", "" }) |name|
        try t.expectError(error.UnsupportedCapabilityDrop, Drops.parse(&.{name}));
    try t.expectError(error.UnsupportedCapability, parse(&.{"CHOWN"}));
}
