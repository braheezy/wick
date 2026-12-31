// Docker Engine v1.52 VolumeCreate, VolumeInspect, VolumeList and
// VolumeDelete. The session worker owns this bounded mirror. The guest
// enumerates ext4 at boot and confirms each change before HTTP success.
const std = @import("std");
const Server = @import("../server.zig");
const mounts = @import("../container/mount.zig");
const Volumes = @This();
const labels = @import("../container/labels.zig");
const wire = @import("volume_wire.zig");

const Name = struct {
    tags: labels.Stored = .{},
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
    item: *const Name,

    pub fn jsonStringify(self: View, writer: *std.json.Stringify) !void {
        const name = self.item.slice();
        var buf: ["/image/cache/wick-volumes/".len + mounts.name_max]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/image/cache/wick-volumes/{s}", .{name}) catch unreachable;
        try writer.write(.{
            .Name = name,
            .Labels = self.item.tags.view(.{}),
            .Scope = "local",
            .Driver = "local",
            .Mountpoint = path,
        });
    }
};

names: [mounts.volumes_max]Name = undefined,
count: usize = 0,
slot_index: u16 = 0,
verbose: bool = false,
grow_gib: u8 = 0,
op: enum {
    idle,
    usage,
    grow,
    scan,
    create,
    mount,
    remove,
    remove_wait,
    initialize,
    snapshot,
    apply,
    archive,
    inspect_size,
} = .idle,
list_size: ?*@import("../engine/InspectSize.zig").List = null,
copy: @import("../copy/Transaction.zig") = .{},
fd: i32 = -1,
pending: Name = .{},
inventory: wire.Packet = .{},
parts: wire.NameParts = .{},
name_sent: usize = 0,
sent: usize = 0,
remaining: [mounts.volumes_max]Name = undefined,
prune_count: usize = 0,
reclaimed: u64 = 0,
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

pub fn clear(self: *Volumes) void {
    for (self.names[0..self.count]) |*item| item.tags.clear();
    self.count = 0;
    self.clearRemaining();
    self.pending.tags.clear();
    self.copy.clear();
    if (self.list_size) |pending| pending.destroy(true);
    self.list_size = null;
}

pub fn begin(self: *Volumes) void {
    self.clear();
    std.debug.assert(self.fd < 0);
    self.* = .{ .op = .scan };
}

// Existing named volumes are read-only catalog lookups at create time.
// Their guest mounts are per slot. Only missing names mutate this catalog.
pub fn requiresReservation(self: *const Volumes, entries: []const mounts.Named) bool {
    for (entries) |entry| {
        if (entry.source != .volume or self.index(entry.name) == null) return true;
    }
    return false;
}

// The server has already verified and staged the image. A missing volume
// holds the create response until PID 1 confirms the directory exists.
// Preflight the entire set before scheduling any directory creation.
// Each positive guest reply advances one name. Confirmed volume data
// survives a later failure, as it does after container removal.
pub fn mountAll(self: *Volumes, fd: i32, entries: []const mounts.Named) !bool {
    return self.mountProject(fd, entries, false);
}

fn anonymous(tags: labels.Stored) !bool {
    var filter = labels.Query{ .count = 1 };
    filter.predicates[0] = "com.docker.volume.anonymous";
    return filter.matches(tags, .{});
}

fn clearRemaining(self: *Volumes) void {
    for (self.remaining[0..self.left]) |*item| item.tags.clear();
    self.left = 0;
}

pub fn mountProject(self: *Volumes, fd: i32, entries: []const mounts.Named, project: bool) !bool {
    if (entries.len > mounts.limit) return error.TooManyMounts;
    var count: usize = 0;
    errdefer for (self.remaining[0..count]) |*item| item.tags.clear();
    for (entries) |item| {
        if (item.source != .volume) continue;
        if (self.index(item.name)) |i| {
            if (item.external and try anonymous(self.names[i].tags)) return error.AnonymousExternalVolume;
            continue;
        }
        if (item.external) return error.MissingExternalVolume;
        for (self.remaining[0..count]) |*other| {
            if (std.mem.eql(u8, other.slice(), item.name)) break;
        } else {
            self.remaining[count] = try Name.init(item.name);
            if (project) self.remaining[count].tags = try projectLabels(item);
            count += 1;
        }
    }
    if (self.count + count > self.names.len) return error.VolumeLimit;
    if (count == 0) return false;
    self.left = count - 1;
    self.pending = self.remaining[self.left];
    self.remaining[self.left].tags = .{};
    self.sent = 0;
    self.fd = fd;
    self.op = .mount;
    return true;
}

pub fn mount(self: *Volumes, fd: i32, name: []const u8) !bool {
    if (self.index(name) != null) return false;
    if (self.count == self.names.len) return error.VolumeLimit;
    self.pending = try Name.init(name);
    self.fd = fd;
    self.op = .mount;
    return true;
}

// Docker Engine v1.52 Mount.VolumeOptions.Labels. Stage the cleanup
// marker with the user labels before sending any volume creation requests.
fn projectLabels(item: mounts.Named) !labels.Stored {
    if (!mounts.anonymousName(item.name)) return labels.Stored.volume(item.volume_labels);
    const allocator = std.heap.smp_allocator;
    var map: std.json.ObjectMap = .empty;
    defer map.deinit(allocator);
    if (item.volume_labels) |value| {
        if (value != .object) return error.InvalidLabels;
        try labels.validate(value.object);
        map = try value.object.clone(allocator);
    }
    try map.put(allocator, "com.docker.volume.anonymous", .{ .string = "" });
    return labels.Stored.volume(.{ .object = map });
}

fn show(fd: i32, item: *const Name, status: []const u8) !void {
    var buf: [256 + 2 * mounts.name_max + wire.maximum]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.json.Stringify.value(View{ .item = item }, .{}, &writer);
    try Server.respond(fd, status, writer.buffered());
}

fn list(self: *const Volumes, fd: i32, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const query = try labels.Query.parse(arena.allocator(), path);
    if (query.all) return error.UnsupportedVolumeFilter;
    var views: [mounts.volumes_max]View = undefined;
    var count: usize = 0;
    var size: usize = 64;
    for (self.names[0..self.count]) |*item| {
        if (!try query.matches(item.tags, .{})) continue;
        views[count] = .{ .item = item };
        count += 1;
        size += 256 + 2 * item.len + item.tags.json.len;
    }
    const buf = try arena.allocator().alloc(u8, size);
    var writer = std.Io.Writer.fixed(buf);
    try std.json.Stringify.value(.{ .Volumes = views[0..count], .Warnings = &[_][]const u8{} }, .{}, &writer);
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
    if (self.op != .idle) return busy(fd);
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, path, "/volumes/prune"))
        return self.prune(server, fd, req);
    const get = std.mem.eql(u8, req.method, "GET");
    if (get and std.mem.eql(u8, path, "/volumes")) {
        return self.list(fd, req.path);
    }
    if (!std.mem.startsWith(u8, path, "/volumes/")) return error.InvalidVolumePath;
    const name = path["/volumes/".len..];
    if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, name, "create")) {
        const parsed = try std.json.parseFromSlice(Create, std.heap.page_allocator, req.body, .{});
        defer parsed.deinit();
        const v = parsed.value;
        if ((v.Driver.len != 0 and !std.mem.eql(u8, v.Driver, "local")) or
            !Create.empty(v.DriverOpts) or v.ClusterVolumeSpec != null)
            return error.UnsupportedVolumeOptions;
        if (self.index(v.Name)) |i| return show(fd, &self.names[i], "201 Created");
        if (self.count == self.names.len) return error.VolumeLimit;
        if (server.pool == null and server.state == .running) return busy(fd);
        self.pending = try Name.init(v.Name);
        self.pending.tags = try labels.Stored.volume(v.Labels);
        self.sent = 0;
        self.op = .create;
    } else {
        const index_found = self.index(name) orelse
            return Server.respond(fd, "404 Not Found", "{\"message\":\"no such volume\"}");
        if (get) return show(fd, &self.names[index_found], "200 OK");
        if (!std.mem.eql(u8, req.method, "DELETE")) return error.BadMethod;
        if (server.pool == null and server.state == .running) return busy(fd);
        if (server.state != .empty and server.detached.usesVolume(name)) return busy(fd);
        if (server.pool) |pool| for (pool.extra) |*peer| {
            if (peer.state != .empty and peer.detached.usesVolume(name)) return busy(fd);
        };
        self.pending = try Name.init(name);
        self.op = .remove;
    }
    self.fd = fd;
}

// Engine v1.52 ContainerDelete(v). Use persisted labels, and retain volumes
// referenced by any other container, including containers which never started.
pub fn containerVolumes(self: *Volumes, target: *Server) !usize {
    std.debug.assert(self.op == .idle);
    var count: usize = 0;
    volumes: for (self.names[0..self.count]) |*item| {
        if (!target.detached.usesVolume(item.slice())) continue;
        if (target.pool) |pool| {
            for (pool.all()) |slot| {
                if (slot == target or slot.state == .empty) continue;
                if (slot.detached.usesVolume(item.slice())) continue :volumes;
            }
        }
        if (!try anonymous(item.tags)) continue;
        std.debug.assert(count < mounts.limit);
        self.remaining[count] = try Name.init(item.slice());
        count += 1;
    }
    return count;
}

pub fn removeContainerVolumes(self: *Volumes, count: usize, target: *Server, fd: i32) void {
    std.debug.assert(self.op == .idle);
    std.debug.assert(count > 0);
    std.debug.assert(count <= mounts.limit);
    std.debug.assert(self.fd < 0);
    self.left = count - 1;
    self.pending = self.remaining[self.left];
    if (target.state == .running) {
        std.debug.assert(target.detached.stop_fd == fd);
        self.slot_index = target.index;
        self.op = .remove_wait;
    } else {
        self.fd = fd;
        self.op = .remove;
    }
}

pub fn containerExited(self: *Volumes, target: *Server) void {
    if (self.op != .remove_wait or self.slot_index != target.index) return;
    std.debug.assert(target.detached.remove_on_exit);
    std.debug.assert(self.fd < 0);
    std.debug.assert(target.detached.stop_fd >= 0);
    self.fd = target.detached.stop_fd;
    target.detached.stop_fd = -1;
    target.detached.grace = null;
    self.slot_index = 0;
    self.op = .remove;
}

pub fn ready(self: *const Volumes) bool {
    return self.op != .idle and self.op != .remove_wait;
}

fn busy(fd: i32) !void {
    try Server.respond(fd, "409 Conflict", "{\"message\":\"volume or guest in use\"}");
}

pub fn command(self: *const Volumes, output: []u8) !usize {
    std.debug.assert(self.ready());
    if (self.op == .grow) return (try std.fmt.bufPrint(output, "1 V G {d}\n", .{self.grow_gib})).len;
    if (self.op == .usage) return (try std.fmt.bufPrint(output, "1 V S\n", .{})).len;
    if (self.op == .inspect_size)
        return (try std.fmt.bufPrint(output, "1 V I {d}\n", .{self.slot_index})).len;
    if (self.op == .archive) return (try std.fmt.bufPrint(output, "1 V A {d}\n", .{self.slot_index})).len;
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
    const data = self.pending.tags.json;
    if ((self.op == .create or self.op == .mount) and self.sent < data.len) {
        var encoded: [24]u8 = undefined;
        const text = wire.encode(data[self.sent..], &encoded);
        return (try std.fmt.bufPrint(output, "1 V T {s}\n", .{text})).len;
    }
    const rest = self.pending.slice()[self.name_sent..];
    if (rest.len > wire.tail_max)
        return (try std.fmt.bufPrint(output, "1 V N {s}\n", .{rest[0..wire.name_chunk]})).len;
    const action: u8 = if (self.prune_count != 0) 'P' else if (self.op == .remove) 'D' else if (data.len != 0) 'M' else 'C';
    return (try std.fmt.bufPrint(output, "1 V {c} {s}\n", .{ action, rest })).len;
}

fn finishCheckpoint(wb: *Server.Writeback, applying: bool) !void {
    if (!applying) {
        try wb.prepare();
        if (wb.apply_required) return;
    }
    try wb.commit();
}

fn scanReply(self: *Volumes, data: []const u8) !void {
    if (std.mem.cutPrefix(u8, data, "N ")) |text| return self.parts.append(text);
    if (std.mem.cutPrefix(u8, data, "T ")) |text| {
        if (self.parts.len != 0) return error.BadVolumeInventory;
        return self.inventory.append(text);
    }
    if (std.mem.eql(u8, data, "-")) {
        if (self.inventory.len != 0 or self.parts.len != 0) return error.BadVolumeInventory;
        self.op = .idle;
        return;
    }
    var item = try Name.init(try self.parts.finish(data));
    errdefer item.tags.clear();
    if (self.inventory.len != 0) {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.smp_allocator, self.inventory.bytes[0..self.inventory.len], .{});
        defer parsed.deinit();
        item.tags = try labels.Stored.volume(parsed.value);
        self.inventory.len = 0;
    }
    try self.add(item);
    return;
}

fn replyQuery(self: *Volumes, server: *Server, data: []const u8) !void {
    defer {
        Server.close(self.fd);
        self.fd = -1;
        self.slot_index = 0;
        self.op = .idle;
    }
    switch (self.op) {
        .grow => {
            if (std.mem.eql(u8, data, "+")) return Server.respond(self.fd, "200 OK", "{}");
            return Server.respond(
                self.fd,
                "409 Conflict",
                "{\"message\":\"cannot grow volume disk, shrinking is unsupported\"}",
            );
        },
        .usage => {
            const usage = @import("../images/disk_usage.zig");
            const stats = usage.Disk.parse(data) catch null;
            const path = if (self.verbose) "/system/df?verbose=1" else "/system/df";
            usage.handle(server, server.image_store.?, self.fd, path, stats) catch {
                Server.respond(self.fd, "500 Internal Server Error", "{}") catch return;
            };
        },
        .inspect_size => {
            @import("../engine/InspectSize.zig").finish(server, self.fd, data) catch |err| {
                std.log.warn("size inspection response failed: {s}", .{@errorName(err)});
            };
        },
        else => unreachable,
    }
}

fn replyListSize(self: *Volumes, data: []const u8) void {
    const pending = self.list_size.?;
    std.debug.assert(self.op == .inspect_size);
    const more = pending.reply(self.fd, data) catch |err| blk: {
        std.log.warn("size list response failed: {s}", .{@errorName(err)});
        break :blk false;
    };
    if (more) return;
    pending.destroy(true);
    self.list_size = null;
    Server.close(self.fd);
    self.fd = -1;
    self.slot_index = 0;
    self.op = .idle;
}

fn replyArchive(self: *Volumes, server: *Server, data: []const u8) void {
    const moved = self.copy.finish(server, self.fd, std.mem.eql(u8, data, "+")) catch false;
    self.copy.clear();
    if (!moved) Server.close(self.fd);
    self.fd = -1;
    self.slot_index = 0;
    self.op = .idle;
}

pub fn reply(self: *Volumes, server: *Server, data: []const u8) !void {
    if (!self.ready()) return error.UnexpectedVolumeReply;
    if (self.list_size != null) return self.replyListSize(data);
    if (self.op == .grow or self.op == .usage or self.op == .inspect_size)
        return self.replyQuery(server, data);
    if (self.op == .archive) return self.replyArchive(server, data);
    if (self.op == .scan) return self.scanReply(data);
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
    if ((self.op == .create or self.op == .mount) and self.sent < self.pending.tags.json.len and std.mem.eql(u8, data, "+")) {
        self.sent = @min(self.sent + wire.chunk, self.pending.tags.json.len);
        return;
    }
    if (self.pending.len - self.name_sent > wire.tail_max and std.mem.eql(u8, data, "+")) {
        self.name_sent += wire.name_chunk;
        return;
    }
    self.name_sent = 0;
    if (self.op == .remove and self.prune_count != 0) return self.pruneReply(data);
    if (self.op == .mount and self.left > 0 and std.mem.eql(u8, data, "+")) {
        try self.add(self.pending);
        server.detached.volumeCreated(self.pending.slice());
        self.left -= 1;
        self.pending = self.remaining[self.left];
        self.remaining[self.left].tags = .{};
        self.sent = 0;
        return;
    }
    if (self.op == .remove and self.left > 0 and std.mem.eql(u8, data, "+")) {
        try self.forget(self.pending.slice());
        self.left -= 1;
        self.pending = self.remaining[self.left];
        return;
    }
    defer {
        self.pending.tags.clear();
        self.clearRemaining();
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
        try self.forget(name);
        Server.respond(self.fd, "204 No Content", "") catch return;
    } else {
        try self.add(self.pending);
        self.pending.tags = .{};
        if (self.op == .mount) {
            server.detached.volumeCreated(name);
            server.created(self.fd) catch server.cancelCreate();
        } else show(self.fd, &self.names[self.count - 1], "201 Created") catch return;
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

test "labeled inventory validates metadata and retains it only on the matching volume" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    const catalog = &server.volume_store;
    defer catalog.clear();
    catalog.begin();
    const json = "{\"com.docker.compose.project\":\"trial\",\"tier\":\"a=b\"}";
    var offset: usize = 0;
    while (offset < json.len) : (offset += wire.chunk) {
        var encoded: [24]u8 = undefined;
        var message: [26]u8 = undefined;
        const text = wire.encode(json[offset..], &encoded);
        try catalog.reply(&server, try std.fmt.bufPrint(&message, "T {s}", .{text}));
    }
    try t.expectError(error.BadVolumeInventory, catalog.reply(&server, "-"));
    try catalog.reply(&server, "trial_data");
    try catalog.reply(&server, "external");
    try catalog.reply(&server, "-");
    try t.expectEqualStrings(json, catalog.names[0].tags.json);
    try t.expectEqualStrings("", catalog.names[1].tags.json);
    const first = mounts.Named{ .name = "trial_data", .target = "/data" };
    const other = mounts.Named{ .name = "external", .target = "/shared" };
    try t.expect(!catalog.requiresReservation(&.{ first, other }));
    try t.expect(catalog.requiresReservation(&.{ first, .{ .name = "missing", .target = "/tmp" } }));
    catalog.begin();
    try catalog.reply(&server, "T W10=");
    try t.expectError(error.InvalidLabels, catalog.reply(&server, "invalid"));
}

test "labeled create holds its response until the guest commits the directory" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    const catalog = &server.volume_store;
    defer catalog.clear();
    const path = "/volumes/create";
    const req = Server.Request{
        .method = "POST",
        .path = path,
        .body =
        \\{"Name":"trial_db","Labels":{"com.docker.compose.project":"trial"}}
        ,
    };
    try catalog.handle(&server, -1, req, path);
    var frame: [32]u8 = undefined;
    var decoded = wire.Packet{};
    for (0..4) |_| {
        const line = frame[0..try catalog.command(&frame)];
        if (std.mem.eql(u8, line, "1 V M trial_db\n")) break;
        try t.expect(std.mem.startsWith(u8, line, "1 V T "));
        try decoded.append(line[6 .. line.len - 1]);
        try catalog.reply(&server, "+");
        try t.expect(catalog.count == 0 and catalog.op == .create);
    } else return error.MissingVolumeCreate;
    try t.expectEqualStrings(catalog.pending.tags.json, decoded.bytes[0..decoded.len]);
    try catalog.reply(&server, "!");
    try t.expect(catalog.op == .idle and catalog.count == 0);
    try t.expectEqual(0, catalog.pending.tags.json.len);
}

test "long names survive command acknowledgements and restart inventory" {
    const t = std.testing;
    var server = Server{ .listener = -1 };
    var catalog = &server.volume_store;
    defer catalog.clear();
    const bytes: [mounts.name_max]u8 = @splat('a');
    for ([_][]const u8{ "nextcloud-postgres_nc_data", "nextcloud-postgres_db_data", bytes[0..24], bytes[0..25], bytes[0..47], &bytes }) |name| {
        catalog.begin();
        try catalog.reply(&server, "-");
        try t.expect(try catalog.mount(-1, name));
        var frame: [32]u8 = undefined;
        var restored = Volumes{ .op = .scan };
        defer restored.clear();
        while (true) {
            const line = frame[0..try catalog.command(&frame)];
            try t.expectEqual('\n', line[line.len - 1]);
            if (line[4] == 'C') {
                try restored.scanReply(line[6 .. line.len - 1]);
                break;
            }
            try t.expectEqual('N', line[4]);
            try restored.scanReply(line[4 .. line.len - 1]);
            try catalog.reply(&server, "+");
        }
        try restored.scanReply("-");
        try t.expectEqualStrings(name, restored.names[0].slice());
    }
}

test "inventory rejects incomplete or oversized volume names" {
    const t = std.testing;
    var catalog = Volumes{ .op = .scan };
    try t.expectError(error.BadVolumeChunk, catalog.scanReply("N partial"));
    const part = "N abcdefghijklmnopqrstuvw";
    try catalog.scanReply(part);
    try t.expectError(error.BadVolumeInventory, catalog.scanReply("-"));
    try t.expectError(error.BadVolumeInventory, catalog.scanReply("T e30="));
    try t.expectError(error.InvalidVolumeName, catalog.scanReply("../bad"));
    for (0..mounts.name_max / wire.name_chunk) |_| try catalog.scanReply(part);
    try t.expectError(error.BadVolumeChunk, catalog.scanReply(part));
    try t.expectError(error.InvalidVolumeName, catalog.scanReply("789"));
}

// Docker Engine v1.52 POST /volumes/prune. Default selection requires
// the persisted anonymous label. Never infer eligibility from a name.
fn selection(arena: std.mem.Allocator, path: []const u8) !labels.Query {
    var query = labels.Query{};
    var all = false;
    if (std.mem.indexOfScalar(u8, path, '?')) |at| {
        const raw = std.mem.cutPrefix(u8, path[at + 1 ..], "filters=") orelse return error.UnsupportedFilter;
        if (raw.len > labels.bytes_max) return error.UnsupportedFilter;
        const copy = try arena.dupe(u8, raw);
        std.mem.replaceScalar(u8, copy, '+', ' ');
        const obj = try std.json.parseFromSliceLeaky(std.json.Value, arena, std.Uri.percentDecodeInPlace(copy), .{});
        if (obj != .object) return error.UnsupportedFilter;
        for (obj.object.keys(), obj.object.values()) |key, values| {
            if (std.mem.eql(u8, key, "label")) {
                try query.collect(values, .label);
            } else if (std.mem.eql(u8, key, "all")) {
                if (values != .object or values.object.count() != 1) return error.UnsupportedFilter;
                const val = values.object.values()[0];
                if (val != .bool or !val.bool) return error.UnsupportedFilter;
                const flag = values.object.keys()[0];
                if (std.mem.eql(u8, flag, "true") or std.mem.eql(u8, flag, "1")) all = true else if (!std.mem.eql(u8, flag, "false") and !std.mem.eql(u8, flag, "0")) return error.UnsupportedFilter;
            } else return error.UnsupportedFilter;
        }
    }
    if (!all) try query.collect(try std.json.parseFromSliceLeaky(std.json.Value, arena, "[\"com.docker.volume.anonymous\"]", .{}), .label);
    return query;
}

fn prune(self: *Volumes, server: *Server, fd: i32, req: Server.Request) !void {
    const pool = server.pool orelse return busy(fd);
    if (self.op != .idle or pool.preparing() != null or req.body.len != 0) return busy(fd);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const filter = selection(arena.allocator(), req.path) catch return Server.respond(fd, "400 Bad Request", "{\"message\":\"unsupported volume filters\"}");
    var n: usize = 0;
    volumes: for (self.names[0..self.count]) |*item| {
        for (pool.all()) |slot| {
            if (slot.state != .empty and slot.detached.usesVolume(item.slice())) continue :volumes;
        }
        if (!try filter.matches(item.tags, .{})) continue;
        self.remaining[n] = try Name.init(item.slice());
        n += 1;
    }
    if (n == 0) return Server.respond(fd, "200 OK", "{\"VolumesDeleted\":[],\"SpaceReclaimed\":0}");
    self.prune_count = n;
    self.reclaimed = 0;
    self.left = n - 1;
    self.pending = self.remaining[self.left];
    self.fd = fd;
    self.op = .remove;
}

fn forget(self: *Volumes, name: []const u8) !void {
    const i = self.index(name) orelse return error.BadVolumeReply;
    self.names[i].tags.clear();
    self.count -= 1;
    self.names[i] = self.names[self.count];
}

fn pruneReply(self: *Volumes, data: []const u8) !void {
    if (std.mem.cutPrefix(u8, data, "+ ")) |hex| {
        const blocks = try std.fmt.parseInt(u32, hex, 16);
        self.reclaimed += @as(u64, blocks) * 4096;
        try self.forget(self.pending.slice());
        if (self.left > 0) {
            self.left -= 1;
            self.pending = self.remaining[self.left];
            return;
        }
    } else if (!std.mem.eql(u8, data, "!")) return error.BadVolumeReply;
    defer {
        Server.close(self.fd);
        self.fd = -1;
        self.prune_count = 0;
        self.left = 0;
        self.op = .idle;
    }
    if (data[0] == '!') {
        Server.respond(self.fd, "500 Internal Server Error", "{\"message\":\"volume removal failed\"}") catch return;
        return;
    }
    var names: [mounts.volumes_max][]const u8 = undefined;
    for (self.remaining[0..self.prune_count], 0..) |*item, i| names[i] = item.slice();
    var bytes: [128 + mounts.volumes_max * (mounts.name_max + 4)]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(.{ .VolumesDeleted = names[0..self.prune_count], .SpaceReclaimed = self.reclaimed }, .{}, &writer);
    Server.respond(self.fd, "200 OK", writer.buffered()) catch return;
}

test "container volume removal selects attached anonymous volumes without other references" {
    const t = std.testing;
    var server = Server{ .listener = -1, .state = .created, .shutdown_fd = 0 };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, &server, 2);
    defer pool.deinit(t.allocator);
    const catalog = &server.volume_store;
    defer catalog.clear();
    server.detached = try @import("../engine/Detached.zig").init(
        "/containers/create?name=app",
        "alpine",
    );
    const tags = "{\"com.docker.volume.anonymous\":\"\"}";
    for ([_][]const u8{ "private", "second", "shared", "unrelated" }) |name| {
        var item = try Name.init(name);
        item.tags.json = try std.heap.smp_allocator.dupe(u8, tags);
        try catalog.add(item);
    }
    const lookalike = "anon0123456789abcdefabcd";
    try catalog.add(try Name.init(lookalike));
    server.detached.setMounts(&.{
        .{ .name = "private", .target = "/a" },
        .{ .name = "private", .target = "/b" },
        .{ .name = "second", .target = "/c" },
        .{ .name = "shared", .target = "/d" },
        .{ .name = lookalike, .target = "/e" },
    });
    const peer = pool.records[1];
    peer.state = .created;
    peer.detached.setMounts(&.{.{ .name = "shared", .target = "/data" }});
    const count = try catalog.containerVolumes(&server);
    try t.expectEqual(2, count);
    try server.handle(-1, .{
        .method = "DELETE",
        .path = "/containers/app?v=true",
        .body = "",
    });
    try t.expectEqual(.empty, server.state);
    try t.expectEqual(.remove, catalog.op);
    var frame: [32]u8 = undefined;
    try t.expectEqualStrings("1 V D second\n", frame[0..try catalog.command(&frame)]);
    try catalog.reply(&server, "+");
    try t.expectEqual(4, catalog.count);
    try t.expectEqualStrings("1 V D private\n", frame[0..try catalog.command(&frame)]);
    try catalog.reply(&server, "+");
    try t.expectEqual(.idle, catalog.op);
    try t.expectEqual(3, catalog.count);
    try t.expect(catalog.index("shared") != null);
    try t.expect(catalog.index("unrelated") != null);
    try t.expect(catalog.index(lookalike) != null);
}

test "external volume mounts never schedule implicit creation" {
    var store = Volumes{};
    const entries = [_]mounts.Named{
        .{ .name = "new-data", .target = "/data" },
        .{ .name = "shared", .target = "/shared", .external = true },
    };
    try std.testing.expectError(error.MissingExternalVolume, store.mountProject(-1, &entries, true));
    try std.testing.expect(store.op == .idle and store.count == 0);
    try store.add(try Name.init("shared"));
    try std.testing.expect(!try store.mountProject(-1, entries[1..], true));
}

test "Compose stages independent volume labels and releases staged metadata on failure" {
    const t = std.testing;
    var store = Volumes{};
    defer store.clear();
    const raw = try std.json.parseFromSlice(std.json.Value, t.allocator, "{\"tier\":\"db\"}", .{});
    defer raw.deinit();
    const entries = [_]mounts.Named{
        .{ .name = "data", .target = "/data", .volume_labels = raw.value },
        .{ .name = "logs", .target = "/logs", .volume_labels = raw.value },
        .{ .name = "missing", .target = "/external", .external = true },
    };
    try t.expectError(error.MissingExternalVolume, store.mountProject(-1, &entries, true));
    try t.expectEqual(0, store.remaining[0].tags.json.len);
    try t.expect(try store.mountProject(-1, entries[0..2], true));
    try t.expectEqualStrings("{\"tier\":\"db\"}", store.pending.tags.json);
    try t.expectEqualStrings(store.pending.tags.json, store.remaining[0].tags.json);
    try t.expect(store.pending.tags.json.ptr != store.remaining[0].tags.json.ptr);
}

test "anonymous volume creation retains user labels and the cleanup marker" {
    const t = std.testing;
    var store = Volumes{};
    defer store.clear();
    const raw = try std.json.parseFromSlice(std.json.Value, t.allocator, "{\"tier\":\"cache\"}", .{});
    defer raw.deinit();
    const entries = [_]mounts.Named{
        .{ .name = "anon01234567890123456789", .target = "/cache", .volume_labels = raw.value },
        .{ .name = "anonabcdefabcdefabcdefab", .target = "/scratch" },
    };
    try t.expect(try store.mountProject(-1, &entries, true));
    try t.expect(try anonymous(store.pending.tags));
    try t.expect(try anonymous(store.remaining[0].tags));
    var filter = labels.Query{ .count = 1 };
    filter.predicates[0] = "tier=cache";
    try t.expect(try filter.matches(store.remaining[0].tags, .{}));
    try t.expect(!try filter.matches(store.pending.tags, .{}));
}
