// Docker Engine v1.52 VolumeCreate, VolumeInspect, VolumeList and
// VolumeDelete. The session worker owns this bounded mirror. The guest
// enumerates ext4 at boot and confirms each change before HTTP success.
const std = @import("std");
const Server = @import("server.zig");
const mounts = @import("mount.zig");
const Volumes = @This();

const Name = struct {
    data: [mounts.name_max]u8 = undefined,
    len: usize = 0,

    fn init(text: []const u8) !Name {
        if (!mounts.validName(text)) return error.InvalidVolumeName;
        var name = Name{ .len = text.len };
        @memcpy(name.data[0..text.len], text);
        return name;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.data[0..self.len];
    }
};

const View = struct {
    name: []const u8,

    pub fn jsonStringify(self: View, writer: *std.json.Stringify) !void {
        var buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/image/cache/wick-volumes/{s}", .{self.name}) catch unreachable;
        try writer.write(.{
            .Name = self.name,
            .Scope = "local",
            .Driver = "local",
            .Mountpoint = path,
        });
    }
};

names: [mounts.volumes_max]Name = undefined,
count: usize = 0,
slot_index: u16 = 0,
op: enum { idle, scan, create, mount, remove, initialize, snapshot, apply } = .idle,
fd: i32 = -1,
pending: Name = .{},
remaining: [mounts.limit]Name = undefined,
left: usize = 0,

fn index(self: *const Volumes, name: []const u8) ?usize {
    for (self.names[0..self.count], 0..) |*item, i| {
        if (std.mem.eql(u8, item.slice(), name)) return i;
    }
    return null;
}

fn add(self: *Volumes, name: Name) !void {
    if (self.count >= self.names.len or self.index(name.slice()) != null)
        return error.BadVolumeInventory;
    self.names[self.count] = name;
    self.count += 1;
}

pub fn begin(self: *Volumes) void {
    std.debug.assert(self.fd < 0);
    self.* = .{ .op = .scan };
}

// The server has already verified and staged the image. A missing volume
// holds the create response until PID 1 confirms the directory exists.
// Preflight the entire set before scheduling any directory creation.
// Each positive guest reply advances one name. Confirmed volume data
// survives a later failure, as it does after container removal.
pub fn mountAll(self: *Volumes, fd: i32, entries: []const mounts.Named) !bool {
    if (entries.len > mounts.limit) return error.TooManyMounts;
    var count: usize = 0;
    for (entries) |item| {
        if (item.source != .volume or self.index(item.name) != null) continue;
        for (self.remaining[0..count]) |*other| {
            if (std.mem.eql(u8, other.slice(), item.name)) break;
        } else {
            self.remaining[count] = try Name.init(item.name);
            count += 1;
        }
    }
    if (self.count + count > self.names.len) return error.VolumeLimit;
    if (count == 0) return false;
    self.left = count - 1;
    return self.mount(fd, self.remaining[self.left].slice());
}

pub fn mount(self: *Volumes, fd: i32, name: []const u8) !bool {
    if (self.index(name) != null) return false;
    if (self.count == self.names.len) return error.VolumeLimit;
    self.pending = try Name.init(name);
    self.fd = fd;
    self.op = .mount;
    return true;
}

fn show(fd: i32, name: []const u8, status: []const u8) !void {
    const view = View{ .name = name };
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.json.Stringify.value(view, .{}, &writer);
    try Server.respond(fd, status, writer.buffered());
}

fn list(self: *const Volumes, fd: i32) !void {
    var views: [mounts.volumes_max]View = undefined;
    for (self.names[0..self.count], 0..) |*name, i| views[i] = .{ .name = name.slice() };
    var buf: [256 * mounts.volumes_max + 64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.json.Stringify.value(.{ .Volumes = views[0..self.count], .Warnings = &[_][]const u8{} }, .{}, &writer);
    try Server.respond(fd, "200 OK", writer.buffered());
}

const Create = struct {
    Name: []const u8,
    Driver: []const u8 = "",
    DriverOpts: ?std.json.Value = null,
    Labels: ?std.json.Value = null,
    ClusterVolumeSpec: ?std.json.Value = null,

    fn empty(value: ?std.json.Value) bool {
        const object = value orelse return true;
        return object == .object and object.object.count() == 0;
    }
};

pub fn handle(self: *Volumes, server: *Server, fd: i32, req: Server.Request, path: []const u8) !void {
    const get = std.mem.eql(u8, req.method, "GET");
    if (get and std.mem.eql(u8, path, "/volumes")) {
        if (req.path.len != path.len) return error.UnsupportedVolumeFilter;
        return self.list(fd);
    }
    if (!std.mem.startsWith(u8, path, "/volumes/")) return error.InvalidVolumePath;
    const name = path["/volumes/".len..];
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, name, "create")) {
        const parsed = try std.json.parseFromSlice(Create, std.heap.page_allocator, req.body, .{});
        defer parsed.deinit();
        const v = parsed.value;
        if ((v.Driver.len != 0 and !std.mem.eql(u8, v.Driver, "local")) or
            !Create.empty(v.DriverOpts) or !Create.empty(v.Labels) or v.ClusterVolumeSpec != null)
            return error.UnsupportedVolumeOptions;
        if (self.index(v.Name) != null) return show(fd, v.Name, "201 Created");
        if (self.count == self.names.len) return error.VolumeLimit;
        if (server.pool == null and server.state == .running) return busy(fd);
        self.pending = try Name.init(v.Name);
        self.op = .create;
    } else {
        if (self.index(name) == null)
            return Server.respond(fd, "404 Not Found", "{\"message\":\"no such volume\"}");
        if (get) return show(fd, name, "200 OK");
        if (!std.mem.eql(u8, req.method, "DELETE")) return error.BadMethod;
        if (server.state == .running or (server.state != .empty and
            server.detached.usesVolume(name))) return busy(fd);
        if (server.pool) |pool| for (pool.extra) |*peer| {
            if (peer.state == .running or (peer.state != .empty and
                peer.detached.usesVolume(name))) return busy(fd);
        };
        self.pending = try Name.init(name);
        self.op = .remove;
    }
    self.fd = fd;
}

fn busy(fd: i32) !void {
    try Server.respond(fd, "409 Conflict", "{\"message\":\"volume or guest in use\"}");
}

pub fn command(self: *const Volumes, output: []u8) !usize {
    std.debug.assert(self.op != .idle);
    if (self.op == .scan) {
        @memcpy(output[0..6], "1 V L\n");
        return 6;
    }
    const checkpoint: ?[]const u8 = switch (self.op) {
        .initialize => "init",
        .snapshot => "scan",
        .apply => "apply",
        else => null,
    };
    if (checkpoint) |verb| {
        return (try std.fmt.bufPrint(output, "1 V W {s}\n", .{verb})).len;
    }
    const action: u8 = if (self.op == .remove) 'D' else 'C';
    return (try std.fmt.bufPrint(output, "1 V {c} {s}\n", .{ action, self.pending.slice() })).len;
}

fn finishCheckpoint(wb: *Server.Writeback, applying: bool) !void {
    if (!applying) {
        try wb.prepare();
        if (wb.apply_required) return;
    }
    try wb.commit();
}

pub fn reply(self: *Volumes, server: *Server, data: []const u8) !void {
    if (self.op == .idle) return error.UnexpectedVolumeReply;
    if (self.op == .scan) {
        if (std.mem.eql(u8, data, "-")) {
            self.op = .idle;
        } else try self.add(try Name.init(data));
        return;
    }
    if (self.op == .initialize or self.op == .snapshot or self.op == .apply) {
        const wb = server.writeback orelse return error.UnexpectedVolumeReply;
        wb.access.store(0, .release);
        const applying = self.op == .apply;
        const result = if (std.mem.eql(u8, data, "C"))
            error.CaseCollision
        else if (!std.mem.eql(u8, data, "+"))
            error.GuestCheckpoint
        else
            finishCheckpoint(wb, applying);
        if (result) |_| {
            if (!applying and wb.apply_required) {
                self.op = .apply;
                return;
            }
            var buf: [128]u8 = undefined;
            const body = try std.fmt.bufPrint(
                &buf,
                "{{\"synced\":true,\"archive\":\"{s}\"}}",
                .{wb.archive_name[0..wb.archive_len]},
            );
            Server.respond(self.fd, "200 OK", body) catch {};
        } else |err| {
            var buf: [2048]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buf);
            try std.json.Stringify.value(.{
                .message = @errorName(err),
                .archive = wb.archive_name[0..wb.archive_len],
                .path = wb.conflict.path[0..wb.conflict.len],
            }, .{}, &writer);
            Server.respond(self.fd, "409 Conflict", writer.buffered()) catch {};
        }
        Server.close(self.fd);
        self.fd = -1;
        self.op = .idle;
        return;
    }
    if (self.op == .mount and self.left > 0 and std.mem.eql(u8, data, "+")) {
        try self.add(self.pending);
        self.left -= 1;
        self.pending = self.remaining[self.left];
        return;
    }
    defer {
        self.left = 0;
        Server.close(self.fd);
        self.fd = -1;
        self.slot_index = 0;
        self.op = .idle;
    }
    if (std.mem.eql(u8, data, "!")) {
        if (self.op == .mount) server.cancelCreate();
        Server.respond(self.fd, "500 Internal Server Error", "{\"message\":\"volume operation failed\"}") catch return;
        return;
    }
    if (!std.mem.eql(u8, data, "+")) return error.BadVolumeReply;
    const name = self.pending.slice();
    if (self.op == .remove) {
        const i = self.index(name) orelse return error.BadVolumeReply;
        self.count -= 1;
        self.names[i] = self.names[self.count];
        Server.respond(self.fd, "204 No Content", "") catch return;
    } else {
        try self.add(self.pending);
        if (self.op == .mount) {
            server.created(self.fd) catch server.cancelCreate();
        } else show(self.fd, name, "201 Created") catch return;
    }
}

test "guest inventory is bounded and rejects malformed names and duplicates" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    var catalog = &server.volume_store;
    catalog.begin();
    try t.expectError(error.InvalidVolumeName, catalog.reply(&server, "../bad"));
    var buf: [32]u8 = undefined;
    for (0..mounts.volumes_max) |i| {
        const key = try std.fmt.bufPrint(&buf, "data{d}", .{i});
        try catalog.reply(&server, key);
    }
    try t.expectError(error.BadVolumeInventory, catalog.reply(&server, "one-more"));
    try catalog.reply(&server, "-");
    try t.expectError(error.UnexpectedVolumeReply, catalog.reply(&server, "+"));
    try t.expectError(error.VolumeLimit, catalog.mount(-1, "new"));
    catalog.begin();
    try catalog.reply(&server, "cache");
    try t.expectError(error.BadVolumeInventory, catalog.reply(&server, "cache"));
    try catalog.reply(&server, "-");
    try t.expect(!try catalog.mount(-1, "cache"));
}

test "guest failure retires pending creation and preserves the existing inventory" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .created };
    const catalog = &server.volume_store;
    const name = "abcdefgh0123456789abcdef";
    try t.expect(try catalog.mount(-1, name));
    var frame: [32]u8 = undefined;
    const n = try catalog.command(&frame);
    try t.expectEqualStrings("1 V C " ++ name ++ "\n", frame[0..n]);
    try catalog.reply(&server, "!");
    try t.expect(server.state == .empty and catalog.op == .idle and catalog.count == 0);
}
