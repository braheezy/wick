// Docker CLI v29.10.2 cli/command/container/opts.go, opts/opts.go.
// Both create and run produce Engine API v1.52 HostConfig. The arena
// owns lists and maps until the create request has been serialized.
const std = @import("std");
const u = @import("util.zig");
const Host = @import("../container/mount.zig").HostConfig;
const Limits = @import("../container/Limits.zig");
const Process = @import("../container/ProcessLimits.zig");
const Log = @import("../container/LogConfig.zig");
const Devices = @import("../container/devices.zig");
const MountLimits = @import("../container/MountLimits.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const Self = @This();
const List = std.ArrayList(Str);
const Map = std.json.ObjectMap;
const eq = std.mem.eql;

domain: Str = "",
groups: List = .empty,
links: List = .empty,
security: List = .empty,
devices: std.ArrayList(std.json.Value) = .empty,
rules: List = .empty,
sysctls: Map = .empty,
storage: Map = .empty,
tmpfs: Map = .empty,
driver: Str = "",
logging: Map = .empty,
process: Process = .{},

pub fn option(self: *Self, a: A, host: *Host, key: Str, value: Str) !void {
    const name = std.mem.cutPrefix(u8, key, "--") orelse return error.InvalidRunOption;
    const id = std.meta.stringToEnum(@import("../compat/flags.zig").Flag, name) orelse return error.InvalidRunOption;
    if (try resource(host, id, value)) return;
    switch (id) {
        .cgroupns => host.CgroupnsMode = value,
        .ipc => host.IpcMode = value,
        .userns => host.UsernsMode = value,
        .domainname => {
            if (value.len != 0) try @import("../network/extra_hosts.zig").validateDomain(value);
            self.domain = value;
        },
        .@"group-add" => try self.groups.append(a, value),
        .link => try self.link(a, value),
        .@"security-opt" => try self.security.append(a, value),
        .device => try self.device(a, value),
        .@"device-cgroup-rule" => try self.rules.append(a, value),
        .@"log-driver" => self.driver = value,
        .@"log-opt" => try pair(a, &self.logging, value),
        .@"storage-opt" => try pair(a, &self.storage, value),
        .tmpfs => {
            const path = std.mem.sliceTo(value, ':');
            const options = if (path.len == value.len) "" else value[path.len + 1 ..];
            try self.tmpfs.put(a, path, .{ .string = options });
        },
        .sysctl => try pair(a, &self.sysctls, value),
        .ulimit => try self.limit(value),
        .umask => {
            if (std.mem.indexOfNone(u8, value, "01234567") != null) return error.InvalidUmask;
            host.Umask = std.fmt.parseInt(u9, value, 8) catch return error.InvalidUmask;
        },
        else => return error.InvalidRunOption,
    }
}

fn resource(host: *Host, id: @import("../compat/flags.zig").Flag, value: Str) !bool {
    switch (id) {
        .@"cpu-period" => host.CpuPeriod = try integer(value),
        .@"cpu-quota" => host.CpuQuota = try integer(value),
        .@"cpu-shares" => host.CpuShares = try integer(value),
        .@"cpuset-cpus" => host.CpusetCpus = value,
        .@"memory-reservation" => host.MemoryReservation = @intCast(try Limits.memory(value)),
        .@"memory-swap" => host.MemorySwap = if (eq(u8, value, "-1")) -1 else @intCast(try Limits.memory(value)),
        .@"memory-swappiness" => host.MemorySwappiness = try integer(value),
        .@"oom-score-adj" => host.OomScoreAdj = try integer(value),
        .@"shm-size" => host.ShmSize = try Limits.memory(value),
        else => return false,
    }
    return true;
}

fn integer(text: Str) !i64 {
    if (std.mem.findScalar(u8, text, '_') != null) return error.InvalidLimits;
    return std.fmt.parseInt(i64, text, 10) catch error.InvalidLimits;
}

fn pair(a: A, map: *Map, text: Str) !void {
    const split = std.mem.findScalar(u8, text, '=') orelse return error.InvalidRunOption;
    if (split == 0) return error.InvalidRunOption;
    try map.put(a, text[0..split], .{ .string = text[split + 1 ..] });
}

fn link(self: *Self, a: A, value: Str) !void {
    const dns = @import("../network/discovery.zig");
    const spec = if (std.mem.findScalar(u8, value, ':') == null)
        try std.fmt.allocPrint(a, "{s}:{s}", .{ value, value })
    else
        value;
    if (!dns.validLink(spec) or self.links.items.len >= dns.link_max) return error.InvalidLink;
    try self.links.append(a, spec);
}

fn device(self: *Self, a: A, value: Str) !void {
    var parts = std.mem.splitScalar(u8, value, ':');
    const source = parts.first();
    const second = parts.next() orelse source;
    const path = std.mem.startsWith(u8, second, "/");
    const target = if (path) second else source;
    const access = if (path) parts.next() orelse "rwm" else second;
    if (parts.next() != null or !Devices.allowed(source, target, access)) return error.UnsupportedDevice;
    const spec = .{ .PathOnHost = source, .PathInContainer = target, .CgroupPermissions = access };
    try self.devices.append(a, try u.parse(a, try u.json(a, spec)));
}

// go-units v0.5.0 ulimit.go ParseUlimit. Docker's UlimitOpt replaces by name.
fn limit(self: *Self, value: Str) !void {
    const split = std.mem.findScalar(u8, value, '=') orelse return error.InvalidUlimit;
    const name = std.meta.stringToEnum(Process.Kind, value[0..split]) orelse return error.InvalidUlimit;
    var parts = std.mem.splitScalar(u8, value[split + 1 ..], ':');
    const soft = try integer(parts.first());
    const hard = if (parts.next()) |raw| try integer(raw) else soft;
    if (parts.next() != null) return error.InvalidUlimit;
    const rule = Process.Rule{ .Name = name, .Soft = soft, .Hard = hard };
    for (self.process.entries[0..self.process.count]) |*old| {
        if (old.Name != name) continue;
        _ = try Process.parse(&.{rule}, null);
        old.* = rule;
        return;
    }
    try self.process.add(rule);
}

pub fn finish(self: *const Self, host: *Host) !void {
    // Validate the namespace and security subset before attaching groups
    // and sysctls, which the Engine consumes separately for managed images.
    if (self.security.items.len != 0) host.SecurityOpt = self.security.items;
    if (!@import("../container/policy.zig").accepts(host.*, "", true)) return error.UnsupportedSecurityOption;
    if (self.groups.items.len != 0) {
        _ = try @import("../container/identity.zig").GroupNames.parse(self.groups.items);
        host.GroupAdd = self.groups.items;
    }
    if (self.links.items.len != 0) host.Links = self.links.items;
    if (self.devices.items.len != 0) host.Devices = self.devices.items;
    if (self.rules.items.len != 0) host.DeviceCgroupRules = self.rules.items;
    if (!Devices.accepts(host.*, true)) return error.UnsupportedDevice;
    if (self.process.count != 0) host.Ulimits = self.process.slice();
    if (self.sysctls.count() != 0) {
        host.Sysctls = .{ .object = self.sysctls };
        _ = try @import("../container/Sysctls.zig").parse(host.Sysctls.?);
    }
    if (self.tmpfs.count() != 0) {
        var limits = MountLimits{};
        for (self.tmpfs.keys(), self.tmpfs.values()) |path, opts| try limits.add(path, opts.string);
        try limits.finish();
        host.Tmpfs = .{ .object = self.tmpfs };
    }
    if (host.ShmSize) |bytes| {
        if (bytes != 0) _ = try MountLimits.requested(bytes, MountLimits.shm_max);
    }
    if (self.storage.count() != 0) {
        host.StorageOpt = .{ .object = self.storage };
        _ = try MountLimits.storage(host.StorageOpt.?);
    }
    if (self.driver.len != 0 or self.logging.count() != 0) {
        host.LogConfig = .{ .Type = self.driver, .Config = .{ .object = self.logging } };
        _ = try Log.parse(host.LogConfig.?);
    }
    _ = try Limits.parse(host.*);
}
