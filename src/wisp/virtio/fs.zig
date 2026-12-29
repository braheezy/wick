// Virtio 1.3 §5.11 and Linux v6.8 fs/fuse/virtio_fs.c. The pinned Zig 0.17.0
// linux/{virtio_fs,fuse}.h UAPI supplies layouts. Negotiate only FUSE 7.31.
const std = @import("std");
pub const abi = @import("virtio_abi");
const mmio = @import("mmio.zig");
const split = @import("split_queue.zig");
pub const Input = abi.fuse_in_header;
const Output = abi.fuse_out_header;
const contents = "hello from wisp\n";
const Errno = std.os.linux.E;

comptime {
    std.debug.assert(@sizeOf(abi.virtio_fs_config) == 40);
    std.debug.assert(@offsetOf(abi.virtio_fs_config, "num_request_queues") == 36);
    std.debug.assert(@sizeOf(Input) == 40);
    std.debug.assert(@alignOf(Input) == 8);
    std.debug.assert(@offsetOf(Input, "unique") == 8);
    std.debug.assert(@sizeOf(Output) == 16);
    std.debug.assert(@sizeOf(abi.fuse_init_out) == 64);
    std.debug.assert(@sizeOf(abi.fuse_entry_out) == 128);
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

// Linux v7.4 fs/fuse/{inode.c:process_init_reply,file.c:fuse_do_direct_io}.
// The pinned ARM64 guest uses 4 KiB pages. Reserve descriptors for the
// request and reply headers. Writes retain their separate snapshot bound.
// Linux 7.4 fs/fuse/inode.c defaults to 256 pages. virtio_fs.c also
// limits max_pages by the virtqueue size minus FUSE_HEADER_OVERHEAD.
const read_pages = if (@import("transfer").wide) 256 else 128;
comptime {
    std.debug.assert(read_pages + 4 <= split.size_max);
}

// Linux v6.8 include/uapi/linux/fuse.h FUSE_BIG_WRITES.
// Include both wire headers so a full negotiated WRITE fits the worker snapshot.
pub const max_write = 32 * 4096;
pub const input_max = @sizeOf(Input) + @sizeOf(abi.fuse_write_in) + max_write;

pub const Device = struct {
    transport: mmio.Transport,
    initialized: bool = false,
    plus: bool = false,
    did_read: bool = false,
    read_bytes: u64 = 0,
    backend: ?Backend = null,

    pub const Backend = struct {
        compare_pages: bool = false,
        place_reads: bool = false,
        place_small_reads: bool = false,
        merge_reads: bool = false,
        context: *anyopaque,
        buffered_reads: bool = false,
        auto_invalidate: bool = false,
        plus: bool = false,
        request: *const fn (*anyopaque, Input, []const u8, *Reply) void,
        reset: *const fn (*anyopaque) void,
    };

    pub fn init(ram: []u8, base: u64) Device {
        var transport = mmio.Transport.init(.{
            .device_id = abi.VIRTIO_ID_FS,
            .vendor_id = 0x575350,
            .queue_count = 2,
            .ram = ram,
            .ram_base = base,
        });
        transport.queue_limit = split.size_max;
        return .{ .transport = transport };
    }

    pub fn read(self: *const Device, offset: u32) u32 {
        if (offset < 0x100) return self.transport.read(@fromBackingInt(offset));
        var config = abi.virtio_fs_config{ .num_request_queues = 1 };
        config.tag[0..4].* = "wisp".*;
        const bytes = std.mem.asBytes(&config);
        const index = offset - 0x100;
        if (index >= bytes.len) return 0;
        if (index > bytes.len - 4) return bytes[index];
        return std.mem.readInt(u32, bytes[index..][0..4], .little);
    }

    pub fn write(self: *Device, register: mmio.Register, value: u32) !void {
        if (self.backend != null) return error.RequiresFsWorker;
        const notified = try self.transport.write(register, value);
        if (register == .status and value == 0) {
            self.initialized = false;
            self.plus = false;
            self.did_read = false;
        }
        const index = notified orelse return;
        var scratch: [split.size_max]split.Buffer = undefined;
        for (0..split.size_max) |_| {
            const chain = try self.transport.take(index, &scratch) orelse break;
            const written = self.exchange(index, chain);
            try self.transport.complete(.{ .index = index, .written_bytes = written });
        }
    }

    // Snapshot bounded input before touching potentially aliased guest output.
    fn exchange(self: *Device, index: u8, chain: []const split.Buffer) u32 {
        var input: [input_max]u8 = undefined;
        var length: usize = 0;
        var capacity: usize = 0;
        for (chain) |buffer| {
            if (buffer.writable) {
                capacity += buffer.bytes.len;
                continue;
            }
            if (buffer.bytes.len > input.len - length) return 0;
            @memcpy(input[length..][0..buffer.bytes.len], buffer.bytes);
            length += buffer.bytes.len;
        }
        var reply = Reply{};
        const written = self.process(index, input[0..length], capacity, &reply);
        if (written == 0) return 0;
        var offset: usize = 0;
        for (chain) |buffer| {
            if (!buffer.writable) continue;
            const count = @min(reply.len - offset, buffer.bytes.len);
            @memcpy(buffer.bytes[0..count], reply.bytes[offset..][0..count]);
            offset += count;
            if (offset == reply.len) break;
        }
        return written;
    }

    /// Input and headers are staged. A backend may place READ data into the supplied vectors.
    pub fn process(self: *Device, index: u8, input: []const u8, capacity: usize, reply: *Reply) u32 {
        const length = input.len;
        if (length < @sizeOf(Input)) return 0;
        const header = decode(Input, input[0..@sizeOf(Input)]);
        if (header.len != length or header.total_extlen != 0) return 0;
        if (header.opcode == abi.FUSE_FORGET or header.opcode == abi.FUSE_BATCH_FORGET) {
            if (self.initialized) {
                if (self.backend) |backend| {
                    backend.request(backend.context, header, input[@sizeOf(Input)..length], reply);
                }
            }
            return 0;
        }
        if (index != 1 or capacity < @sizeOf(Output)) return 0;

        reply.len = @sizeOf(Output);
        reply.status = 0;
        reply.capacity = capacity - @sizeOf(Output);
        self.dispatch(header, input[@sizeOf(Input)..length], reply);
        if (reply.len > capacity) return 0;
        const out = Output{ .len = reply.len, .unique = header.unique, .@"error" = reply.status };
        @memcpy(reply.bytes[0..@sizeOf(Output)], std.mem.asBytes(&out));
        if (reply.status == 0) {
            if (header.opcode == abi.FUSE_INIT) {
                const flags = @sizeOf(Output) + @offsetOf(abi.fuse_init_out, "flags");
                const accepted = std.mem.readInt(u32, reply.bytes[flags..][0..4], .little);
                self.plus = accepted & abi.FUSE_DO_READDIRPLUS != 0;
                self.initialized = true;
            }
            if (header.opcode == abi.FUSE_DESTROY) {
                self.initialized = false;
                self.plus = false;
            }
            if (header.opcode == abi.FUSE_READ) {
                self.did_read = true;
                self.read_bytes +|= reply.len - @sizeOf(Output);
            }
        }
        return reply.len;
    }

    fn dispatch(self: *Device, header: Input, body: []const u8, reply: *Reply) void {
        if (header.opcode == abi.FUSE_INIT) {
            if (self.initialized) return reply.fail(.INVAL);
            if (body.len != @sizeOf(abi.fuse_init_in)) return reply.fail(.INVAL);
            const request = decode(abi.fuse_init_in, body);
            if (request.major != 7 or request.minor < 31) return reply.fail(.PROTO);
            // Linux v7.4 fs/fuse/file.c fuse_readahead. Linux may queue
            // ahead while the worker still owns only one staged request.
            const buffered = self.backend != null and self.backend.?.buffered_reads;
            var supported: u32 = abi.FUSE_BIG_WRITES | abi.FUSE_MAX_PAGES;
            if (self.backend != null and self.backend.?.plus) supported |= abi.FUSE_DO_READDIRPLUS;
            if (buffered) {
                supported |= abi.FUSE_ASYNC_READ;
                // Linux v7.4 fs/fuse/file.c fuse_cache_read_iter and
                // inode.c fuse_change_attributes compare size and mtime.
                if (self.backend.?.auto_invalidate) supported |= abi.FUSE_AUTO_INVAL_DATA;
            }
            return reply.put(abi.fuse_init_out{
                .major = 7,
                .minor = 31,
                .max_write = max_write,
                .max_readahead = if (buffered) @min(request.max_readahead, Reply.payload_max) else 0,
                .flags = request.flags & supported,
                .max_pages = if (request.flags & abi.FUSE_MAX_PAGES != 0) read_pages else 0,
            });
        }
        if (!self.initialized) return reply.fail(.PROTO);
        if (header.opcode == abi.FUSE_READDIRPLUS and !self.plus) return reply.fail(.NOSYS);
        if (self.backend) |backend| {
            if (header.opcode == abi.FUSE_DESTROY) {
                if (body.len != 0) return reply.fail(.INVAL);
                return backend.reset(backend.context);
            }
            return backend.request(backend.context, header, body, reply);
        }
        const node = header.nodeid;
        switch (header.opcode) {
            abi.FUSE_LOOKUP => {
                if (node != 1 or !std.mem.eql(u8, body, "hello\x00")) return reply.fail(.NOENT);
                reply.put(abi.fuse_entry_out{ .nodeid = 2, .attr = attributes(2) });
            },
            abi.FUSE_GETATTR => {
                if (body.len != @sizeOf(abi.fuse_getattr_in)) return reply.fail(.INVAL);
                if (node != 1 and node != 2) return reply.fail(.NOENT);
                reply.put(abi.fuse_attr_out{ .attr = attributes(node) });
            },
            abi.FUSE_OPEN => {
                if (body.len != @sizeOf(abi.fuse_open_in)) return reply.fail(.INVAL);
                if (node != 2) return reply.fail(.NOENT);
                if (decode(abi.fuse_open_in, body).flags & 3 != 0) return reply.fail(.ROFS);
                reply.put(abi.fuse_open_out{ .fh = 2 });
            },
            abi.FUSE_READ => {
                if (body.len != @sizeOf(abi.fuse_read_in)) return reply.fail(.INVAL);
                const request = decode(abi.fuse_read_in, body);
                if (node != 2 or request.fh != 2) return reply.fail(.BADF);
                const start = @min(contents.len, request.offset);
                const size = @min(contents.len - start, request.size);
                reply.data(contents[start..][0..size]);
            },
            abi.FUSE_RELEASE => {
                if (body.len != @sizeOf(abi.fuse_release_in)) return reply.fail(.INVAL);
                if (node != 2) return reply.fail(.BADF);
                const release = decode(abi.fuse_release_in, body);
                if (release.fh != 2) return reply.fail(.BADF);
            },
            abi.FUSE_DESTROY => if (body.len != 0) return reply.fail(.INVAL),
            else => reply.fail(.NOSYS),
        }
    }
};

pub fn decode(comptime T: type, bytes: []const u8) T {
    std.debug.assert(bytes.len == @sizeOf(T));
    return std.mem.bytesToValue(T, bytes[0..@sizeOf(T)]);
}

fn attributes(node: u64) abi.fuse_attr {
    return .{
        .ino = node,
        .mode = if (node == 1) 0o040555 else 0o100444,
        .nlink = if (node == 1) 2 else 1,
        .size = if (node == 1) 0 else contents.len,
        .blksize = 4096,
    };
}

// Private Linux 7.4 extension in guest/kernel/generation.h:wisp_compare_batch.
// The reply contains only the cookie on success. An error forces a refill.
pub const Compare = struct {
    pub const opcode = 0x57530001;
    pub const cookie: u64 = 0x574953504f4b;
    pub const parts_max = 128;
    pub const part_max = 128 * 1024;
    pub const Span = []const volatile u8;

    comptime {
        std.debug.assert(parts_max + 4 <= split.size_max);
        std.debug.assert(@sizeOf(abi.fuse_read_in) == 40);
    }
};

pub const Reply = struct {
    pub const header_size = @sizeOf(Output);
    pub const payload_max = read_pages * 4096;
    pub const directory_max = 128 * 1024;
    pub const size_max = @sizeOf(Output) + payload_max;
    // Only the bytes are guest-controlled. Addresses and lengths are staged.
    comparison: []const Compare.Span = &.{},
    // Snapshot of write-only destinations. Never read guest data through these.
    vectors: []const std.posix.iovec = &.{},
    placed: bool = false,
    bytes: [size_max]u8 = undefined,

    len: u32 = @sizeOf(Output),
    status: i32 = 0,
    capacity: usize = payload_max,

    pub fn payload(self: *Reply) []u8 {
        return self.bytes[@sizeOf(Output)..];
    }

    pub fn fail(self: *Reply, code: Errno) void {
        self.status = -@as(i32, @backingInt(code));
    }

    pub fn put(self: *Reply, value: anytype) void {
        self.data(std.mem.asBytes(&value));
    }

    fn data(self: *Reply, bytes: []const u8) void {
        std.debug.assert(bytes.len <= self.bytes.len - @sizeOf(Output));
        @memcpy(self.bytes[@sizeOf(Output)..][0..bytes.len], bytes);
        self.len += @intCast(bytes.len);
    }
};

test "fragmented INIT preserves unique and commits only after a complete response" {
    var ram: [256]u8 = @splat(0);
    var device = Device.init(&ram, 0);
    try std.testing.expectEqual(@as(u32, 26), device.read(8));
    try std.testing.expectEqual(@as(u32, 0x70736977), device.read(0x100));
    try std.testing.expectEqual(@as(u32, 1), device.read(0x124));
    // Independent little-endian Linux 7.39 wire fixture split inside the input header.
    ram[0] = 104;
    ram[4] = 26;
    ram[8] = 0x12;
    ram[15] = 0x34;
    ram[40] = 7;
    ram[44] = 39;
    // Independent Linux v6.8 fuse.h offsets and BIG_WRITES bit.
    ram[52] = 1 << 5;
    var chain = [_]split.Buffer{
        .{ .bytes = ram[0..11], .writable = false },
        .{ .bytes = ram[11..104], .writable = false },
        .{ .bytes = ram[128..133], .writable = true },
        .{ .bytes = ram[133..207], .writable = true },
    };
    try std.testing.expectEqual(@as(u32, 0), device.exchange(1, &chain));
    try std.testing.expect(!device.initialized);
    try std.testing.expectEqual(@as(u8, 0), ram[128]);
    chain[3].bytes = ram[133..208];
    ram[0] = 103;
    try std.testing.expectEqual(@as(u32, 0), device.exchange(1, &chain));
    ram[0] = 104;
    try std.testing.expectEqual(@as(u32, 0), device.exchange(0, &chain));
    try std.testing.expectEqual(@as(u32, 80), device.exchange(1, &chain));
    try std.testing.expectEqualSlices(u8, ram[8..16], ram[136..144]);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0, 31, 0, 0, 0 }, ram[144..152]);
    try std.testing.expectEqual(1 << 5, std.mem.readInt(u32, ram[156..160], .little));
    try std.testing.expectEqual(131072, std.mem.readInt(u32, ram[164..168], .little));
    try std.testing.expectEqual(0, std.mem.readInt(u16, ram[172..174], .little));
    try std.testing.expect(device.initialized);
    try device.write(.status, 0);
    try std.testing.expect(!device.initialized);
    // Linux fuse.h FUSE_MAX_PAGES is bit 22, max_pages at output offset 28.
    ram[54] = 1 << 6;
    try std.testing.expectEqual(@as(u32, 80), device.exchange(1, &chain));
    try std.testing.expectEqual((1 << 22) | (1 << 5), std.mem.readInt(u32, ram[156..160], .little));
    try std.testing.expectEqual(read_pages, std.mem.readInt(u16, ram[172..174], .little));
    try std.testing.expectEqual(131072, std.mem.readInt(u32, ram[164..168], .little));
}

test "buffered INIT bounds readahead and gates automatic invalidation" {
    const Mock = struct {
        fn request(_: *anyopaque, _: Input, _: []const u8, _: *Reply) void {
            unreachable;
        }
        fn reset(_: *anyopaque) void {}
    };
    var ram: [1]u8 = undefined;
    var device = Device.init(&ram, 0);
    device.backend = .{ .context = &ram, .request = Mock.request, .reset = Mock.reset };
    const Case = struct {
        buffered: bool,
        auto: bool = false,
        offered: u32,
        bytes: u32,
        expected: u32,
    };
    const auto = abi.FUSE_AUTO_INVAL_DATA;
    for ([_]Case{
        .{ .buffered = false, .offered = 1, .bytes = 4096, .expected = 0 },
        .{ .buffered = true, .auto = true, .offered = 0, .bytes = 4096, .expected = 4096 },
        .{ .buffered = false, .auto = true, .offered = auto, .bytes = 4096, .expected = 0 },
        .{ .buffered = true, .offered = auto, .bytes = 4096, .expected = 4096 },
        .{ .buffered = true, .auto = true, .offered = auto | 1, .bytes = 4096, .expected = 4096 },
        .{ .buffered = true, .offered = 1, .bytes = 1048576, .expected = Reply.payload_max },
    }) |case| {
        device.backend.?.buffered_reads = case.buffered;
        device.backend.?.auto_invalidate = case.auto;
        var reply = Reply{};
        const init = abi.fuse_init_in{
            .major = 7,
            .minor = 31,
            .flags = case.offered,
            .max_readahead = case.bytes,
        };
        device.dispatch(.{ .opcode = abi.FUSE_INIT }, std.mem.asBytes(&init), &reply);
        try std.testing.expectEqual(0, reply.status);
        const expected_flags = if (!case.buffered) 0 else if (case.auto)
            case.offered
        else
            case.offered & 1;
        try std.testing.expectEqual(case.expected, std.mem.readInt(u32, reply.payload()[8..12], .little));
        try std.testing.expectEqual(expected_flags, std.mem.readInt(u32, reply.payload()[12..16], .little));
    }
}

test "read bounds, missing names, unsupported operations and forget" {
    var ram: [256]u8 = @splat(0);
    var device = Device.init(&ram, 0);
    device.initialized = true;
    var chain = [_]split.Buffer{
        .{ .bytes = ram[0..80], .writable = false },
        .{ .bytes = ram[128..], .writable = true },
    };
    ram[0] = 80;
    ram[4] = 15;
    ram[16] = 2;
    ram[40] = 2;
    @memset(ram[48..60], 0xff);
    try std.testing.expectEqual(@as(u32, 16), device.exchange(1, &chain));
    try std.testing.expectEqual(@as(u8, 0), ram[132]);
    try std.testing.expectEqual(0, device.read_bytes);
    @memset(ram[48..56], 0);
    ram[48] = 6;
    try std.testing.expectEqual(@as(u32, 26), device.exchange(1, &chain));
    try std.testing.expectEqualSlices(u8, "from wisp\n", ram[144..154]);
    try std.testing.expectEqual(10, device.read_bytes);
    ram[0] = 43;
    ram[4] = 1;
    ram[16] = 1;
    ram[40..43].* = "..\x00".*;
    chain[0].bytes = ram[0..43];
    try std.testing.expectEqual(@as(u32, 16), device.exchange(1, &chain));
    try std.testing.expectEqual(@as(i32, -2), std.mem.readInt(i32, ram[132..136], .little));
    ram[4] = 255;
    try std.testing.expectEqual(@as(u32, 16), device.exchange(1, &chain));
    try std.testing.expectEqual(@as(i32, -38), std.mem.readInt(i32, ram[132..136], .little));
    ram[4] = 2;
    try std.testing.expectEqual(@as(u32, 0), device.exchange(0, &chain));
}
