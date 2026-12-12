// Single-vCPU Linux probe. macOS 27.2 SDK Hypervisor/hv_vm.h and
// sys/mman.h. Never change backing while HVF or a worker can use the RAM.
const Self = @This();
const std = @import("std");
const hvf = @import("hvf");
const balloon = @import("wisp").balloon;
const host_bytes = 16384;
const target_pages = 64 * 1024 * 1024 / balloon.page_bytes;
pub const ram_bytes = 256 * 1024 * 1024;
const groups = ram_bytes / host_bytes;
comptime {
    std.debug.assert(host_bytes == balloon.group_bytes);
    std.debug.assert(target_pages * balloon.page_bytes < ram_bytes);
}

masks: [groups]u8 = undefined,
device: balloon.Device = undefined,
cycles: u8 = 0,
phase: enum { ready, inflating, deflating, resumed } = .ready,
started: std.Io.Timestamp = .zero,
before: usize = 0,
idle: usize = 0,
released: usize = 0,
inflate_ns: i96 = 0,
deflate_ns: i96 = 0,

fn resident(self: *Self) !usize {
    const ram = self.device.transport.ram;
    if (hvf.getpagesize() != host_bytes or ram.len != ram_bytes or
        @intFromPtr(ram.ptr) % host_bytes != 0) return error.HostPageSize;
    var status: [groups]u8 = undefined;
    if (hvf.mincore(ram.ptr, ram.len, @ptrCast(&status)) != 0) return error.Residency;
    var bytes: usize = 0;
    for (status) |bits| {
        if (bits & hvf.MINCORE_INCORE != 0) bytes += host_bytes;
    }
    return bytes;
}

fn protectRings(self: *Self, transport: anytype) !void {
    for (&transport.queues) |*slot| {
        const queue = slot.active orelse continue;
        if (queue.inFlight() != 0) return error.BorrowedPages;
        for ([_][]const u8{ queue.descriptors, queue.available, queue.used }) |region| {
            const start = @intFromPtr(region.ptr) - @intFromPtr(transport.ram.ptr);
            const last = (start + region.len - 1) / host_bytes;
            for (self.masks[start / host_bytes .. last + 1]) |mask| {
                if (mask == 15) return error.BalloonOverlapsQueue;
            }
        }
    }
}

fn discard(self: *Self, devices: anytype) !void {
    std.debug.assert(self.device.reached());
    try self.protectRings(&self.device.transport);
    try self.protectRings(&devices.control.transport);
    try self.protectRings(&devices.net.transport);
    try self.protectRings(&devices.block.transport);
    try self.protectRings(&devices.fs.transport);
    // Unmapping the whole VM evicts unrelated hot translations. Keep the
    // rest of RAM mapped. A failed replacement aborts the boot before reentry.
    // Anonymous backing faults in on demand, including after device reset.
    var cursor: usize = 0;
    const flags = hvf.MAP_ANON | hvf.MAP_PRIVATE | hvf.MAP_FIXED;
    while (self.device.nextRun(&cursor)) |bytes| {
        const t = &self.device.transport;
        const ipa = t.ram_base + (@intFromPtr(bytes.ptr) - @intFromPtr(t.ram.ptr));
        if (hvf.hv_vm_unmap(ipa, bytes.len) != hvf.HV_SUCCESS) return error.RangeUnmap;
        const result = hvf.mmap(bytes.ptr, bytes.len, hvf.PROT_READ | hvf.PROT_WRITE, flags, -1, 0);
        if (result != @as(?*anyopaque, @ptrCast(bytes.ptr))) return error.ReclaimFailed;
        const permissions = hvf.HV_MEMORY_READ | hvf.HV_MEMORY_WRITE | hvf.HV_MEMORY_EXEC;
        if (hvf.hv_vm_map(bytes.ptr, ipa, bytes.len, permissions) != hvf.HV_SUCCESS)
            return error.RangeMap;
        self.released += bytes.len;
    }
}

fn target(self: *Self, pages: u32) !void {
    try self.device.setTarget(pages);
    if (hvf.hv_gic_set_spi(38, true) != hvf.HV_SUCCESS) return error.BalloonInterrupt;
}

fn resumeGuest(self: *Self, io: std.Io, devices: anytype, server: *@import("wick")) !void {
    self.phase = .resumed;
    self.started = std.Io.Clock.awake.now(io);
    server.memory = .resuming;
    try devices.control.respond("1 GO\n");
    if (hvf.hv_gic_set_spi(35, devices.control.transport.interruptAsserted()) != hvf.HV_SUCCESS)
        return error.ControlInterrupt;
}

pub fn update(self: *Self, io: std.Io, devices: anytype, busy: bool) !void {
    const server: *@import("wick") = @ptrCast(@alignCast(devices.control.handler.?.context));
    switch (self.phase) {
        .ready => {
            if (server.memory != .idle) return;
            if (self.cycles >= 2 or server.number != '1' + self.cycles) return error.InvalidIdle;
            self.before = try self.resident();
            self.released = 0;
            self.started = std.Io.Clock.awake.now(io);
            if (devices.trial.baseline) {
                self.idle = self.before;
                return self.resumeGuest(io, devices, server);
            }
            self.phase = .inflating;
            try self.target(target_pages);
        },
        .inflating => {
            if (self.device.target != target_pages) return error.BalloonReset;
            if (!self.device.reached() or busy) return;
            try self.discard(devices);
            self.inflate_ns = self.started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            self.idle = try self.resident();
            self.started = std.Io.Clock.awake.now(io);
            self.phase = .deflating;
            try self.target(0);
        },
        .deflating => {
            if (self.device.transport.status == 0) return error.BalloonReset;
            if (!self.device.reached()) return;
            self.deflate_ns = self.started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            try self.resumeGuest(io, devices, server);
        },
        .resumed => {
            if (server.memory != .hot) return;
            const touch_ns = self.started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            const restored = try self.resident();
            self.cycles += 1;
            std.log.info("balloon cycle={d} before={d} idle={d} restored={d} replaced={d} " ++
                "reclaim_ns={d} deflate_ns={d} touch_ns={d}", .{
                self.cycles, self.before, self.idle, restored, self.released, self.inflate_ns, self.deflate_ns, touch_ns,
            });
            server.memory = .ready;
            self.phase = .ready;
        },
    }
}
