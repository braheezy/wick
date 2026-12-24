// Host-only Virtio 1.3 §§2.7 and 5.2 fixture. One producer, one worker, warm RAM disk.
const std = @import("std");
const Worker = @import("virtio/BlockWorker.zig");
const block = @import("virtio/block.zig");
const split = @import("virtio/split_queue.zig");

const page_bytes = 4096;
const request_bytes = page_bytes + 17;
const depth_max = 8;
const queue_size = 32;
const available = 512;
const used = 640;
const headers = 1024;
const statuses = 1280;
const operations = 16384;
const warmup = 1024;
const Operation = enum(u8) { read, write };

comptime {
    std.debug.assert(depth_max == split.batch_max);
    std.debug.assert(depth_max * 3 <= queue_size);
    std.debug.assert(operations + warmup <= std.math.maxInt(u16));
}

pub fn main(init: std.process.Init) !void {
    std.debug.print("warm RAM disk, 4096 bytes/request, {d} measured requests per case\n", .{operations});
    for ([_]Operation{ .read, .write }) |operation| {
        try measure(init.io, operation, 1, 1);
        try measure(init.io, operation, depth_max, 1);
        try measure(init.io, operation, depth_max, depth_max);
    }
}

fn wake(_: u64) void {}

fn measure(io: std.Io, operation: Operation, depth: usize, limit: usize) !void {
    var ram: [(depth_max + 1) * page_bytes]u8 = @splat(0);
    var disk: [depth_max * page_bytes]u8 = @splat(0);
    var staging: [depth_max * request_bytes]u8 = undefined;
    var samples: [operations]u64 = undefined;
    var device = block.Device.init(.{ .ram = &ram, .base = 0, .disk = &disk });
    device.transport.status = 15;
    device.transport.driver_features = 1 << 32;
    device.transport.queues[0].active = try split.Queue.init(&ram, 0, .{
        .size = queue_size,
        .descriptors = 0,
        .available = available,
        .used = used,
    });
    prepare(&ram, operation, depth);
    // Limit the worker with its existing byte budget, keeping producer depth constant.
    var worker = Worker{
        .io = io,
        .device = &device,
        .wake = wake,
        .wake_id = 0,
        .staging = staging[0 .. limit * request_bytes],
    };
    try worker.start();
    defer worker.shutdown() catch @panic("benchmark shutdown failed");
    const count = @divExact(operations, depth);
    const skip = @divExact(warmup, depth);
    var total_ns: u64 = 0;
    for (0..skip + count) |round| {
        const payload = ram[page_bytes..][0 .. depth * page_bytes];
        const backing = disk[0..payload.len];
        const source = if (operation == .read) backing else payload;
        for (0..depth) |i| {
            @memset(source[i * page_bytes ..][0..page_bytes], @truncate(round + i));
        }
        @memset(ram[statuses..][0..depth], 0xff);
        const end: u16 = @intCast((round + 1) * depth);
        const elapsed = try runBatch(&worker, &ram, end, depth, limit);
        if (!std.mem.eql(u8, backing, payload)) return error.BadPayload;
        if (!std.mem.allEqual(u8, ram[statuses..][0..depth], 0)) return error.BadStatus;
        if (round >= skip) {
            samples[round - skip] = elapsed;
            total_ns += elapsed;
        }
    }
    report(samples[0..count], total_ns, operation, depth, limit);
}

fn runBatch(worker: *Worker, ram: []u8, end: u16, depth: usize, limit: usize) !u64 {
    const start = std.Io.Clock.awake.now(worker.io);
    std.mem.writeInt(u16, ram[available + 2 ..][0..2], end, .little);
    try worker.write(.queue_notify, 0);
    for (0..@divExact(depth, limit)) |_| {
        if (!worker.busy or worker.count != limit) return error.UnexpectedBatch;
        worker.finished.waitUncancelable(worker.io);
        try worker.poll();
    }
    if (worker.busy) return error.PendingWork;
    const elapsed = start.durationTo(std.Io.Clock.awake.now(worker.io));
    if (std.mem.readInt(u16, ram[used + 2 ..][0..2], .little) != end) return error.BadUsed;
    try worker.write(.interrupt_ack, 1);
    return @intCast(elapsed.toNanoseconds());
}

fn prepare(ram: []u8, operation: Operation, depth: usize) void {
    // Ring size is divisible by depth, so every burst can reuse the same heads.
    std.debug.assert(queue_size % depth == 0);
    for (0..queue_size) |slot| ram[available + 4 + slot * 2] = @intCast(slot % depth * 3);
    for (0..depth) |i| {
        const header = headers + 16 * i;
        ram[header] = @backingInt(operation);
        const sector = i * @divExact(page_bytes, block.sector_bytes);
        std.mem.writeInt(u64, ram[header + 8 ..][0..8], sector, .little);
        descriptor(ram, i * 3, header, 16, 1);
        const flags: u8 = if (operation == .read) 3 else 1;
        descriptor(ram, i * 3 + 1, (i + 1) * page_bytes, page_bytes, flags);
        descriptor(ram, i * 3 + 2, statuses + i, 1, 2);
    }
}

fn descriptor(ram: []u8, index: usize, address: usize, length: u32, flags: u8) void {
    const bytes = ram[index * 16 ..][0..16];
    std.mem.writeInt(u64, bytes[0..8], address, .little);
    std.mem.writeInt(u32, bytes[8..12], length, .little);
    bytes[12] = flags;
    bytes[14] = @intCast(index + 1);
}

fn report(samples: []u64, total_ns: u64, operation: Operation, depth: usize, limit: usize) void {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const iops = operations * std.time.ns_per_s / total_ns;
    std.debug.print("{s} depth={d} batch={d} iops={d} burst_p50_ns={d} burst_p99_ns={d}\n", .{
        @tagName(operation),                        depth, limit, iops, samples[samples.len / 2 - 1],
        samples[(samples.len * 99 + 99) / 100 - 1],
    });
}
