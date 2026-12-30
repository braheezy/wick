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

pub fn start(slot: *Server, fd: i32) !void {
    const primary = slot.primary();
    const catalog = &primary.volume_store;
    if (slot.pool == null or !primary.volumes or !slot.imageBase().overlay or
        !slot.staged or catalog.op != .idle)
        return Server.respond(
            fd,
            "409 Conflict",
            "{\"message\":\"container size requires a managed overlay root\"}",
        );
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
