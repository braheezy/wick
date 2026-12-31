// Wick pool v1. POST /wick/prepare accepts only a local image reference.
// Borrow one slot for the existing image transport, never a container config.
// The lifecycle worker pins its base through the guest exit acknowledgement.
const std = @import("std");
const Server = @import("../server.zig");
const wire = @import("../compose/wire.zig");

pub fn begin(server: *Server, fd: i32, request: Server.Request) !void {
    if (!server.serving()) return error.PreparationBusy;
    const pool = server.pool orelse return error.PreparationBusy;
    if (!server.guest_progress or !server.prepared.overlay or server.volume_store.op != .idle or !pool.admits(false))
        return error.PreparationBusy;
    if (request.body.len == 0 or request.body.len > 256) return error.InvalidImage;
    const store = server.image_store orelse return error.MissingStore;
    const digest = try store.resolve(request.body);
    var active: usize = 0;
    for (pool.all()) |slot| {
        if (slot.warming) {
            if (slot.imageBase().matches(digest)) return error.PreparationBusy;
            active += 1;
        }
        if (slot.preparation) |job| {
            if (job.digest) |pending| if (std.mem.eql(u8, &pending, &digest)) return error.PreparationBusy;
            active += 1;
        }
    }
    if (active >= @min(wire.parallel_max, server.guest_cpus)) return error.PreparationBusy;
    const slot = try pool.available("");
    slot.mount_pins = .empty;
    slot.base_index = try pool.selectBase(digest);
    pool.target = slot;
    pool.dirty.set(slot.index);
    if (slot.imageBase().matches(digest)) return launch(slot, fd, request.body);
    slot.preparation = .{ .fd = fd, .digest = digest, .exclusive = false };
}

pub fn launch(slot: *Server, fd: i32, name: []const u8) !void {
    const pool = slot.pool.?;
    pool.target = slot;
    pool.dirty.set(slot.index);
    const store = slot.image_store orelse return error.MissingStore;
    const dir = slot.image_stage orelse return error.MissingStore;
    const number = Server.slots.id(slot.index);
    try slot.assignId(number);
    // No image command, environment overrides, secrets, binds or users.
    try store.stageMounted(dir, name, .{ .prepare_only = true, .cmd = &.{"."}, .entrypoint = &.{}, .user = "65534" }, &.{}, .{}, "", "", slot.index, slot.imageBase());
    slot.staged = true;
    slot.detached.logs.clear();
    slot.detached = .{ .enabled = true };
    slot.execution = .{};
    slot.number = number;
    slot.online = false;
    slot.connected = false;
    slot.bindings = .{};
    slot.requested_bindings = .{};
    slot.vip_port = 0;
    slot.automatic = true;
    slot.warming = true;
    slot.extraction = .{ .fd = fd, .pending = true, .wait_exit = true };
    slot.state = .running;
    slot.start_pending = true;
}
