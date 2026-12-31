// Serialize size inspection on the existing pool volume command channel.
const std = @import("std");
const Server = @import("../server.zig");
const Sizes = @import("../container/inspect_size.zig").Sizes;
const launch = @import("../container/launch.zig");

fn materialize(slot: *Server) !void {
    if (!slot.inline_stage) return;
    const packet = slot.startup orelse return error.MissingSettings;
    const io = slot.image_store.?.io;
    var file = try slot.image_stage.?.createFileAtomic(io, launch.paths[slot.index], .{
        .replace = false,
        .permissions = .fromMode(0o600),
    });
    defer file.deinit(io);
    var length: [8]u8 = @splat(0);
    std.mem.writeInt(u64, &length, packet.len, .little);
    try file.file.writeStreamingAll(io, launch.magic);
    try file.file.writeStreamingAll(io, &length);
    try file.file.writeStreamingAll(io, packet.bytes[0..packet.len]);
    try file.link(io);
    packet.destroy();
    slot.startup = null;
    slot.inline_stage = false;
}

fn supported(slot: *Server) bool {
    return slot.pool != null and slot.primary().volumes and slot.imageBase().overlay and
        slot.staged and slot.state != .empty and slot.detached.mount_limits.upper == null;
}

fn unavailable(fd: i32) !void {
    return Server.respond(fd, "409 Conflict", "{\"message\":\"container size requires a managed overlay root\"}");
}

pub fn start(slot: *Server, fd: i32) !void {
    const catalog = &slot.primary().volume_store;
    if (!supported(slot) or catalog.op != .idle) return unavailable(fd);
    if (slot.state == .created) try materialize(slot);
    catalog.slot_index = slot.index;
    catalog.fd = fd;
    catalog.op = .inspect_size;
}

pub fn finish(slot: *Server, fd: i32, data: []const u8) !void {
    const sizes = Sizes.parse(data) catch
        return Server.respond(
            fd,
            "500 Internal Server Error",
            "{\"message\":\"unable to measure container filesystem\"}",
        );
    if (slot.state == .empty)
        return Server.respond(fd, "500 Internal Server Error", "{}");
    try slot.detached.inspect(slot, fd, &slot.identity, sizes);
}

// Capture list metadata before issuing scans. Each reply fills a fixed-width
// JSON field in that snapshot, keeping the HTTP response and slot ordering intact.
pub const List = struct {
    const Entry = struct {
        slot: *Server,
        id: @FieldType(Server, "identity"),
        offset: usize,
    };
    const placeholder = ",\"SizeRw\":              0,\"SizeRootFs\":              0}";
    const allocator = std.heap.page_allocator;
    pub const entry_extra = placeholder.len - 1;

    bytes: []u8,
    length: usize = 0,
    // Entries are initialized by append before count advances.
    entries: [@import("../transport/slots.zig").max]Entry,
    count: usize = 0,
    next: usize = 0,

    pub fn create(bytes: []u8) !*List {
        const self = try allocator.create(List);
        self.bytes = bytes;
        self.length = 0;
        self.count = 0;
        self.next = 0;
        return self;
    }

    pub fn destroy(self: *List, free_bytes: bool) void {
        if (free_bytes) allocator.free(self.bytes);
        allocator.destroy(self);
    }

    pub fn append(self: *List, slot: *Server, writer: *std.Io.Writer) !void {
        std.debug.assert(self.count < self.entries.len);
        std.debug.assert(writer.buffered()[writer.end - 1] == '}');
        writer.undo(1);
        self.entries[self.count] = .{
            .slot = slot,
            .id = slot.identity,
            .offset = writer.end,
        };
        self.count += 1;
        try writer.writeAll(placeholder);
    }

    fn schedule(self: *List) !void {
        std.debug.assert(self.next < self.count);
        const entry = self.entries[self.next];
        const slot = entry.slot;
        if (!std.mem.eql(u8, &entry.id, &slot.identity) or !supported(slot))
            return error.SizeUnavailable;
        if (slot.state == .created) try materialize(slot);
        slot.primary().volume_store.slot_index = slot.index;
    }

    pub fn start(self: *List, fd: i32, length: usize) !bool {
        std.debug.assert(self.count > 0);
        const catalog = &self.entries[0].slot.primary().volume_store;
        if (catalog.op != .idle) {
            try unavailable(fd);
            return false;
        }
        self.schedule() catch {
            try unavailable(fd);
            return false;
        };
        self.length = length;
        catalog.list_size = self;
        catalog.fd = fd;
        catalog.op = .inspect_size;
        return true;
    }

    // True means another scan is queued on the same serialized channel.
    pub fn reply(self: *List, fd: i32, data: []const u8) !bool {
        std.debug.assert(self.next < self.count);
        const entry = self.entries[self.next];
        const sizes = Sizes.parse(data) catch {
            try Server.respond(fd, "500 Internal Server Error", "{\"message\":\"unable to measure container filesystem\"}");
            return false;
        };
        if (!std.mem.eql(u8, &entry.id, &entry.slot.identity)) {
            try unavailable(fd);
            return false;
        }
        const fields = try std.fmt.bufPrint(
            self.bytes[entry.offset..][0..placeholder.len],
            ",\"SizeRw\":{d: >15},\"SizeRootFs\":{d: >15}}}",
            .{ sizes.writable, sizes.root },
        );
        std.debug.assert(fields.len == placeholder.len);
        self.next += 1;
        if (self.next == self.count) {
            try Server.respond(fd, "200 OK", self.bytes[0..self.length]);
            return false;
        }
        self.schedule() catch {
            try unavailable(fd);
            return false;
        };
        return true;
    }
};

test "size list selects slots before scanning and keeps each reply with its row" {
    const t = std.testing;
    const c = @import("c");
    const primary = try t.allocator.create(Server);
    defer t.allocator.destroy(primary);
    primary.* = .{ .listener = -1, .volumes = true, .prepared = .{ .overlay = true } };
    var pool: Server.Pool = undefined;
    try pool.init(t.allocator, primary, 2);
    defer pool.deinit(t.allocator);
    const peer = pool.records[1];
    primary.state = .running;
    primary.staged = true;
    primary.identity = @splat('a');
    peer.state = .created;
    peer.staged = true;
    peer.identity = @splat('b');
    peer.detached.created_ns = 1;
    defer peer.staged = false;
    defer primary.volume_store.clear();

    const catalog = &primary.volume_store;
    var pair: [2]i32 = undefined;
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    const first_reader = pair[1];
    defer Server.close(first_reader);
    try primary.detached.list(primary, pair[0], "/containers/json?all=1&size=true&limit=2");
    try t.expectEqual(.inspect_size, catalog.op);
    try t.expectEqual(@as(u16, 1), catalog.slot_index);
    try catalog.reply(peer, "+ 000000000000 000000000aaa");
    try t.expectEqual(.inspect_size, catalog.op);
    try t.expectEqual(@as(u16, 0), catalog.slot_index);
    try catalog.reply(primary, "+ 000000000123 ffffffffffff");
    try t.expectEqual(.idle, catalog.op);
    try t.expect(catalog.list_size == null);
    var response: [8192]u8 = undefined;
    const count = c.recv(pair[1], &response, response.len, c.MSG_WAITALL);
    try t.expect(count > 0);
    const body = std.mem.indexOf(u8, response[0..@intCast(count)], "\r\n\r\n").? + 4;
    const rows = try std.json.parseFromSlice([]struct {
        Id: []const u8,
        SizeRw: u48,
        SizeRootFs: u48,
    }, t.allocator, response[body..@intCast(count)], .{ .ignore_unknown_fields = true });
    defer rows.deinit();
    try t.expectEqual(@as(usize, 2), rows.value.len);
    try t.expectEqualStrings(&peer.identity, rows.value[0].Id);
    try t.expectEqual(@as(u48, 0), rows.value[0].SizeRw);
    try t.expectEqual(@as(u48, 0xaaa), rows.value[0].SizeRootFs);
    try t.expectEqualStrings(&primary.identity, rows.value[1].Id);
    try t.expectEqual(@as(u48, 0x123), rows.value[1].SizeRw);
    try t.expectEqual(std.math.maxInt(u48), rows.value[1].SizeRootFs);

    // An ordinary running-only request selects the primary and a failed
    // measurement releases the shared channel without returning partial JSON.
    try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair));
    defer Server.close(pair[1]);
    try primary.detached.list(primary, pair[0], "/containers/json?size=1");
    try t.expectEqual(@as(u16, 0), catalog.slot_index);
    try t.expectEqual(@as(usize, 1), catalog.list_size.?.count);
    try catalog.reply(primary, "!");
    try t.expectEqual(.idle, catalog.op);
    try t.expect(catalog.list_size == null);
    const size = c.recv(pair[1], &response, response.len, c.MSG_WAITALL);
    try t.expect(size > 0);
    try t.expect(std.mem.startsWith(u8, response[0..@intCast(size)], "HTTP/1.1 500"));

    // Disabled and invalid size requests never retain the socket or scan a root.
    for ([_][]const u8{ "false", "bad" }) |value| {
        var sockets: [2]i32 = @splat(-1);
        try t.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sockets));
        defer Server.close(sockets[0]);
        defer Server.close(sockets[1]);
        var path_buffer: [64]u8 = @splat(0);
        const path = try std.fmt.bufPrint(&path_buffer, "/containers/json?all=1&size={s}", .{value});
        try primary.detached.list(primary, sockets[0], path);
        try t.expectEqual(.idle, catalog.op);
        const length = c.recv(sockets[1], &response, response.len, c.MSG_DONTWAIT);
        try t.expect(length > 0);
        const bytes = response[0..@intCast(length)];
        if (std.mem.eql(u8, value, "false")) {
            try t.expect(std.mem.startsWith(u8, bytes, "HTTP/1.1 200"));
            try t.expect(std.mem.indexOf(u8, bytes, "SizeRw") == null);
            try t.expect(std.mem.indexOf(u8, bytes, "SizeRootFs") == null);
        } else {
            try t.expect(std.mem.startsWith(u8, bytes, "HTTP/1.1 400"));
        }
    }
}
