// Docker Engine API v1.52 SystemInfo and SystemVersion. Report the active
// guest rather than pending settings, which apply at the next VM launch.
const std = @import("std");
const Server = @import("../server.zig");
const image = @import("../images/image.zig");
const catalog = @import("../images/catalog.zig");
const release = @import("release").version;
const Str = []const u8;

pub fn version(fd: i32) !void {
    var bytes: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(.{
        .Platform = .{ .Name = "Wick" },
        .Version = release,
        .ApiVersion = "1.52",
        .Os = "linux",
        .Arch = "arm64",
    }, .{}, &out);
    try Server.respond(fd, "200 OK", out.buffered());
}

const Info = struct {
    Name: Str = "wick",
    SystemTime: Str,
    ServerVersion: Str = release,
    // Buildx v0.39.1 util/dockerutil/features.go uses DriverStatus to
    // distinguish the Docker exporter from an OCI snapshotter.
    Driver: Str = "wick",
    DriverStatus: []const [2]Str = &.{},
    OSType: Str = "linux",
    Architecture: Str = "aarch64",
    NCPU: u32,
    MemTotal: u64,
    Images: usize,
    Containers: usize = 0,
    ContainersRunning: usize = 0,
    ContainersStopped: usize = 0,
    ContainersPaused: usize = 0,

    fn record(self: *Info, slot: *const Server) void {
        if (slot.warming) return;
        switch (slot.state) {
            .empty => return,
            .created, .exited => self.ContainersStopped += 1,
            .running => if (slot.detached.paused) {
                self.ContainersPaused += 1;
            } else {
                self.ContainersRunning += 1;
            },
        }
        self.Containers += 1;
    }
};

// Match ImageList's grouping by manifest. Cache only this count, since
// container state changes independently of the image directory generation.
fn countImages(cache: *catalog.Cache, store: image.Store) !usize {
    const key = "\x00info-images";
    if (try cache.get(store, key)) |bytes| return std.fmt.parseInt(usize, bytes, 10);
    const memory = try store.allocator.alloc(u8, 256 * 1024);
    defer store.allocator.free(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const arena = fixed.allocator();
    const refs = try catalog.entries(store, arena);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.ensureTotalCapacity(arena, @intCast(refs.len));
    for (refs) |*ref| seen.putAssumeCapacity(&ref.digest, {});
    var buf: [20]u8 = undefined;
    cache.add(key, try std.fmt.bufPrint(&buf, "{d}", .{seen.count()}));
    return seen.count();
}

pub fn info(server: *Server, store: image.Store, fd: i32) !void {
    const primary = server.primary();
    const c = @import("c");
    var timestamp: [31]u8 = @splat(0);
    const now = c.clock_gettime_nsec_np(c.CLOCK_REALTIME);
    var result = Info{
        .SystemTime = std.mem.trimEnd(u8, @import("timestamp.zig").stamp(now, &timestamp), " "),
        .NCPU = primary.guest_cpus,
        .MemTotal = primary.guest_bytes,
        .Images = try countImages(&primary.catalog, store),
    };
    if (primary.pool) |pool| {
        for (pool.all()) |slot| result.record(slot);
    } else result.record(primary);
    var bytes: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(result, .{}, &out);
    try Server.respond(fd, "200 OK", out.buffered());
}

test "info counts each occupied slot once including paused and never-started containers" {
    var info_value = Info{ .SystemTime = "", .NCPU = 2, .MemTotal = 8 << 30, .Images = 0 };
    var slot = Server{ .listener = -1 };
    info_value.record(&slot);
    slot.state = .created;
    info_value.record(&slot);
    slot.state = .running;
    info_value.record(&slot);
    slot.detached.paused = true;
    info_value.record(&slot);
    slot.state = .exited;
    info_value.record(&slot);
    try std.testing.expectEqual(4, info_value.Containers);
    try std.testing.expectEqual(2, info_value.ContainersStopped);
    try std.testing.expectEqual(1, info_value.ContainersRunning);
    try std.testing.expectEqual(1, info_value.ContainersPaused);
}
