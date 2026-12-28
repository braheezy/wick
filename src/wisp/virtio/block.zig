const std = @import("std");
const split = @import("split_queue.zig");
const mmio = @import("mmio.zig");

// Virtio 1.3 §5.2.4 and §5.2.6. The caller owns the disk backing.
pub const sector_bytes = 512;
const feature_flush = 1 << 9;
// Virtio 1.3 §5.2.3–4, Zig 0.17.0 linux/virtio_blk.h. Bound the
// product of both advertised limits by the worker's staging budget.
const abi = @import("virtio_abi");
const feature_size = 1 << abi.VIRTIO_BLK_F_SIZE_MAX;
const feature_segments = 1 << abi.VIRTIO_BLK_F_SEG_MAX;
const size_offset = 0x100 + @offsetOf(abi.virtio_blk_config, "size_max");
const segments_offset = 0x100 + @offsetOf(abi.virtio_blk_config, "seg_max");
const segment_bytes = 64 * 1024;
const segment_count = 128;
pub const file_staging_bytes = segment_bytes * segment_count + 16 + 1;
comptime {
    std.debug.assert(size_offset == 0x108 and segments_offset == 0x10c);
    std.debug.assert(segment_count + 2 <= split.size_default);
    std.debug.assert(file_staging_bytes == 8 * 1024 * 1024 + 17);
}

// Virtio 1.3 §5.2.3–5.2.6, VIRTIO_BLK_F_DISCARD. One range per request.
const feature_discard = 1 << 13;
const max_discard_sectors = 32768;

// Single writer (the FIFO block worker or the synchronous owner).
// Track a bounded union of dirty byte ranges. Fragmentation falls back
// to a full sync. The first flush covers writes from a previous VM.
pub const Dirty = struct {
    const Range = struct { start: usize, end: usize };
    ranges: [32]Range = undefined,
    count: usize = 0,
    whole: bool = true,

    fn add(self: *Dirty, start: usize, end: usize) void {
        std.debug.assert(start <= end);
        if (self.whole or start == end) return;
        var merged = Range{ .start = start, .end = end };
        var i: usize = 0;
        while (i < self.count) {
            const range = self.ranges[i];
            if (range.end < merged.start or range.start > merged.end) {
                i += 1;
                continue;
            }
            merged.start = @min(merged.start, range.start);
            merged.end = @max(merged.end, range.end);
            self.count -= 1;
            self.ranges[i] = self.ranges[self.count];
        }
        if (self.count == self.ranges.len) {
            self.whole = true;
            return;
        }
        self.ranges[self.count] = merged;
        self.count += 1;
    }
};

pub const Device = struct {
    transport: mmio.Transport,
    disk: []u8,
    // Borrowed until worker shutdown. Positional I/O lets a sparse file
    // report ENOSPC as VIRTIO_BLK_S_IOERR instead of faulting a mapping.
    backing: ?struct { io: std.Io, file: std.Io.File, bytes: usize } = null,

    discard: ?Discard = null,

    sync: ?*const fn ([]u8) anyerror!void = null,
    flush_count: u64 = 0,
    sync_granularity: usize = 0,
    dirty: Dirty = .{},

    const Discard = *const fn (std.Io.File, u64, u64) anyerror!void;

    pub fn enableDiscard(self: *Device, callback: Discard) void {
        std.debug.assert(self.backing != null);
        self.discard = callback;
        self.transport.device_features |= feature_discard;
    }

    pub fn initFile(ram: []u8, base: u64, io: std.Io, file: std.Io.File) !Device {
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size == 0 or stat.size % sector_bytes != 0)
            return error.InvalidBlockFile;
        var device = init(.{ .ram = ram, .base = base, .disk = &.{} });
        device.transport.device_features |= feature_size | feature_segments;
        device.backing = .{ .io = io, .file = file, .bytes = std.math.cast(usize, stat.size) orelse return error.InvalidBlockFile };
        return device;
    }

    pub fn capacityBytes(self: *const Device) usize {
        return if (self.backing) |b| b.bytes else self.disk.len;
    }

    fn flush(self: *Device) !void {
        if (self.backing) |b| return b.file.sync(b.io);
        const sync = self.sync orelse return;
        if (self.sync_granularity == 0 or self.dirty.whole) {
            try sync(self.disk);
        } else {
            for (self.dirty.ranges[0..self.dirty.count]) |range| {
                try sync(self.disk[range.start..range.end]);
            }
        }
        // A failed sync must retain the entire write set for retry.
        self.dirty.count = 0;
        self.dirty.whole = false;
    }

    fn wrote(self: *Device, start: usize, end: usize) void {
        const unit = self.sync_granularity;
        if (unit == 0 or start == end) return;
        std.debug.assert(std.math.isPowerOfTwo(unit));
        std.debug.assert(end <= self.disk.len);
        const first = std.mem.alignBackward(usize, start, unit);
        const last = std.mem.alignBackward(usize, end - 1, unit);
        self.dirty.add(first, last + @min(unit, self.disk.len - last));
    }

    pub fn init(options: struct { ram: []u8, base: u64, disk: []u8 }) Device {
        std.debug.assert(options.disk.len % sector_bytes == 0);
        return .{
            .transport = mmio.Transport.init(.{
                .device_id = 2,
                .vendor_id = 0x575350,
                .device_features = feature_flush,
                .ram = options.ram,
                .ram_base = options.base,
            }),
            .disk = options.disk,
        };
    }

    pub fn read(self: *const Device, offset: u32) u32 {
        const capacity = self.capacityBytes() / sector_bytes;
        return switch (offset) {
            0x100 => @truncate(capacity),
            0x104 => @truncate(capacity >> 32),
            size_offset => if (self.backing != null) segment_bytes else 0,
            segments_offset => if (self.backing != null) segment_count else 0,
            0x124 => if (self.discard != null) max_discard_sectors else 0,
            0x128 => if (self.discard != null) 1 else 0,
            0x12c => if (self.discard != null) 8 else 0,
            else => self.transport.read(@fromBackingInt(offset)),
        };
    }

    pub fn process(self: *Device, chain: []const split.Buffer, features: u64) !u32 {
        return self.processStaged(chain, features, null);
    }

    // Only BlockWorker supplies a contiguous packet. Preserve the original
    // descriptors until validation has checked every direction and length.
    pub fn processStaged(self: *Device, chain: []const split.Buffer, features: u64, packet: ?[]u8) !u32 {
        if (chain.len < 2) return error.MissingBlockStatus;
        const status = chain[chain.len - 1];
        if (!status.writable or status.bytes.len != 1) return error.InvalidBlockStatus;
        const data = chain[1 .. chain.len - 1];
        const written = self.transfer(chain[0], data, features, packet) catch |failure| {
            status.bytes[0] = if (failure == error.UnsupportedRequest) 2 else 1;
            return 1;
        };
        status.bytes[0] = 0;
        return written + 1;
    }

    fn trim(self: *Device, data: []const split.Buffer, features: u64) !u32 {
        const callback = self.discard orelse return error.UnsupportedRequest;
        if (features & feature_discard == 0) return error.UnsupportedRequest;
        if (data.len != 1 or data[0].writable or data[0].bytes.len != 16) return error.InvalidDiscard;
        const record = data[0].bytes[0..16].*;
        const first = std.mem.readInt(u64, record[0..8], .little);
        const count = std.mem.readInt(u32, record[8..12], .little);
        if (std.mem.readInt(u32, record[12..16], .little) != 0) return error.UnsupportedRequest;
        const backing = self.backing orelse return error.UnsupportedRequest;
        const sectors = backing.bytes / sector_bytes;
        if (count == 0 or count > max_discard_sectors or first >= sectors or count > sectors - first)
            return error.InvalidSector;
        try callback(backing.file, first * sector_bytes, @as(u64, count) * sector_bytes);
        return 0;
    }

    fn transfer(
        self: *Device,
        header: split.Buffer,
        buffers: []const split.Buffer,
        features: u64,
        packet: ?[]u8,
    ) !u32 {
        if (header.writable or header.bytes.len != 16) return error.InvalidHeader;
        const operation = std.mem.readInt(u32, header.bytes[0..4], .little);
        const sector = std.mem.readInt(u64, header.bytes[8..16], .little);
        if (operation == 4) {
            if (features & feature_flush == 0) {
                return error.UnsupportedRequest;
            }
            if (buffers.len != 0 or sector != 0) return error.InvalidFlush;
            try self.flush();
            self.flush_count += 1;
            return 0;
        }
        if (operation == 11) return self.trim(buffers, features);
        if (operation > 1) return error.UnsupportedRequest;
        const reading = operation == 0;
        if (sector >= self.capacityBytes() / sector_bytes) return error.InvalidSector;
        const start = sector * sector_bytes;
        if (features & feature_segments != 0 and buffers.len > segment_count) return error.InvalidLength;
        var size: usize = 0;
        // Validate the entire scatter/gather request before mutating disk or guest buffers.
        for (buffers) |buffer| {
            if (features & feature_size != 0 and buffer.bytes.len > segment_bytes) return error.InvalidLength;
            if (buffer.writable != reading) return error.InvalidDirection;
            if (buffer.bytes.len > self.capacityBytes() - start - size) return error.InvalidSector;
            size += buffer.bytes.len;
        }
        if (size % sector_bytes != 0 or size >= std.math.maxInt(u32)) return error.InvalidLength;
        var offset = start;
        // The worker packs [header][data segments][status] without gaps.
        // Issue a single positional operation without touching guest RAM.
        // SAFETY: the sole entry is initialized before returning the slice.
        var merged: [1]split.Buffer = undefined;
        const spans = if (packet) |bytes| blk: {
            std.debug.assert(bytes.len == 16 + size + 1);
            merged[0] = .{ .bytes = bytes[16..][0..size], .writable = reading };
            break :blk &merged;
        } else buffers;
        for (spans) |buffer| {
            if (self.backing) |b| {
                if (reading) {
                    if (try b.file.readPositionalAll(b.io, buffer.bytes, offset) != buffer.bytes.len)
                        return error.ShortBlockRead;
                } else try b.file.writePositionalAll(b.io, buffer.bytes, offset);
            } else {
                const data = self.disk[offset..][0..buffer.bytes.len];
                if (reading) @memcpy(buffer.bytes, data) else @memcpy(data, buffer.bytes);
            }
            offset += buffer.bytes.len;
        }
        if (!reading) {
            if (self.backing == null) self.wrote(start, offset);
            if (features & feature_flush == 0) try self.flush();
        }
        return if (reading) @intCast(size) else 0;
    }
};

test "a write crossing the last sector leaves the entire disk intact" {
    var disk: [512]u8 = @splat(0);
    var ram: [1041]u8 = @splat(0);
    ram[0] = 1;
    ram[16] = 42;
    var device = Device.init(.{ .ram = &ram, .base = 0, .disk = &disk });
    const chain = [_]split.Buffer{
        .{ .bytes = ram[0..16], .writable = false },
        .{ .bytes = ram[16..528], .writable = false },
        .{ .bytes = ram[528..1040], .writable = false },
        .{ .bytes = ram[1040..], .writable = true },
    };
    try std.testing.expectEqual(@as(u32, 1), try device.process(&chain, 0));
    try std.testing.expectEqual(@as(u8, 1), ram[1040]);
    try std.testing.expectEqual(@as(u8, 0), disk[0]);
}

test "page flush merges dirty writes and preserves the full set after failure" {
    const t = std.testing;
    const Sink = struct {
        var lengths: [6]usize = undefined;
        var calls: usize = 0;

        fn sync(bytes: []u8) !void {
            lengths[calls] = bytes.len;
            calls += 1;
            if (calls == 3) return error.FlushFailed;
        }
    };
    var disk: [4608]u8 = undefined;
    var ram: [512]u8 = @splat(0);
    var device = Device.init(.{ .ram = &ram, .base = 0, .disk = &disk });
    device.sync = Sink.sync;
    device.sync_granularity = 1024;
    try device.flush();
    var header: [16]u8 = @splat(0);
    header[0] = 1;
    const request = split.Buffer{ .bytes = &header, .writable = false };
    const data = [_]split.Buffer{.{ .bytes = &ram, .writable = false }};
    for ([_]u8{ 0, 4, 2, 8 }) |sector| {
        header[8] = sector;
        try t.expectEqual(0, try device.transfer(request, &data, feature_flush, null));
    }
    try t.expectEqual(2, device.dirty.count);
    try t.expectError(error.FlushFailed, device.flush());
    try t.expectEqual(2, device.dirty.count);
    try device.flush();
    try device.flush();
    try t.expectEqual(0, device.dirty.count);
    // Without negotiated FLUSH each write is synchronous.
    try t.expectEqual(0, try device.transfer(request, &data, 0, null));
    const expected = [_]usize{ 4608, 3072, 512, 3072, 512, 512 };
    try t.expectEqualSlices(usize, &expected, Sink.lengths[0..Sink.calls]);
}

test "fragmented writes overflow to a whole disk flush" {
    var dirty = Dirty{ .whole = false };
    for (0..dirty.ranges.len + 1) |i| dirty.add(i * 2, i * 2 + 1);
    try std.testing.expect(dirty.whole);
}

test "file backing reads the last sector and rejects a crossing write before I/O" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "disk", .{ .read = true });
    defer file.close(t.io);
    try file.setLength(t.io, 1025);
    try t.expectError(error.InvalidBlockFile, Device.initFile(&.{}, 0, t.io, file));
    try file.setLength(t.io, 1024);
    var device = try Device.initFile(&.{}, 0, t.io, file);
    try t.expectEqual(2, device.read(0x100));
    var header: [16]u8 = @splat(0);
    header[0] = 1;
    header[8] = 1;
    var data: [1024]u8 = @splat(42);
    var status: [1]u8 = .{255};
    var chain = [_]split.Buffer{
        .{ .bytes = &header, .writable = false },
        .{ .bytes = data[0..512], .writable = false },
        .{ .bytes = &status, .writable = true },
    };
    try t.expectEqual(1, try device.process(&chain, 0));
    try t.expectEqual(0, status[0]);
    @memset(&data, 0);
    chain[1].bytes = &data;
    try t.expectEqual(1, try device.process(&chain, 0));
    try t.expectEqual(1, status[0]);
    header[0] = 0;
    chain[1] = .{ .bytes = data[0..512], .writable = true };
    try t.expectEqual(513, try device.process(&chain, 0));
    try t.expectEqual(0, status[0]);
    try t.expectEqualSlices(u8, &@as([512]u8, @splat(42)), data[0..512]);
}

test "discard validates the complete range before invoking the backing callback" {
    const t = std.testing;
    const Probe = struct {
        var calls: usize = 0;
        fn punch(_: std.Io.File, offset: u64, length: u64) !void {
            try t.expectEqual(4096, offset);
            try t.expectEqual(4096, length);
            calls += 1;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "disk", .{});
    defer file.close(t.io);
    try file.setLength(t.io, 8192);
    var device = try Device.initFile(&.{}, 0, t.io, file);
    device.enableDiscard(Probe.punch);
    var record: [16]u8 = @splat(0);
    record[0] = 8;
    record[8] = 8;
    var data = [_]split.Buffer{.{ .bytes = &record, .writable = false }};
    try t.expectError(error.UnsupportedRequest, device.trim(&data, 0));
    try t.expectEqual(0, try device.trim(&data, feature_discard));
    record[8] = 9;
    try t.expectError(error.InvalidSector, device.trim(&data, feature_discard));
    @memset(record[0..8], 255);
    try t.expectError(error.InvalidSector, device.trim(&data, feature_discard));
    data[0].writable = true;
    try t.expectError(error.InvalidDiscard, device.trim(&data, feature_discard));
    try t.expectEqual(1, Probe.calls);
}

test "file worker validates the full scatter list before using packed payload" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "segments", .{ .read = true });
    defer file.close(t.io);
    try file.setLength(t.io, 1024);
    var device = try Device.initFile(&.{}, 0, t.io, file);
    const features = feature_flush | feature_segments | feature_size;
    try t.expectEqual(features, device.read(0x010) & features);
    try t.expectEqual(65536, device.read(0x108));
    try t.expectEqual(128, device.read(0x10c));
    var packet: [16 + 1024 + 1]u8 = @splat(0);
    packet[0] = 1;
    var chain = [_]split.Buffer{
        .{ .bytes = packet[0..16], .writable = false },
        .{ .bytes = packet[16..528], .writable = false },
        .{ .bytes = packet[528..1040], .writable = false },
        .{ .bytes = packet[1040..], .writable = true },
    };
    @memset(chain[1].bytes, 42);
    @memset(chain[2].bytes, 73);
    try t.expectEqual(1, try device.processStaged(&chain, features, &packet));
    try t.expectEqual(0, packet[1040]);
    @memset(packet[16..1040], 99);
    chain[2].writable = true;
    try t.expectEqual(1, try device.processStaged(&chain, features, &packet));
    try t.expectEqual(1, packet[1040]);
    chain[1].writable = true;
    packet[0] = 0;
    try t.expectEqual(1025, try device.processStaged(&chain, features, &packet));
    try t.expectEqual(0, packet[1040]);
    try t.expectEqualSlices(u8, &@as([512]u8, @splat(42)), chain[1].bytes);
    try t.expectEqualSlices(u8, &@as([512]u8, @splat(73)), chain[2].bytes);
    const too_many: [segment_count + 1]split.Buffer = @splat(chain[1]);
    try t.expectError(error.InvalidLength, device.transfer(chain[0], &too_many, features, null));
    var oversized: [segment_bytes + 1]u8 = @splat(0);
    chain[1].bytes = &oversized;
    try t.expectError(error.InvalidLength, device.transfer(chain[0], chain[1..2], features, null));
}
