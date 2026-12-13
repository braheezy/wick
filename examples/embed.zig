const std = @import("std");
const wisp = @import("wisp");
const config = @import("config");
const Vm = wisp.Vm;
const boots = @import("host").boots;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != (if (config.disk) 3 else 2)) return error.ExpectedKernelAndConfiguredDisk;
    const layout = try Vm.boot.calculate(config.ram_mib);
    const images: Vm.Images = .{
        .cpu_count = config.cpus,
        .ram_mib = config.ram_mib,
        .kernel = try std.Io.Dir.cwd().readFileAlloc(io, args[1], allocator, .limited(layout.dtb_offset)),
        .dtb = @embedFile("dtb"),
        .initramfs = @embedFile("initramfs"),
    };
    if (config.recovery) {
        const recovery = @import("recovery");
        try recovery.verify(io, images);
        if (config.disk) try recovery.verifyLinuxStop(io, images);
    }
    if (config.disk) {
        const file = try std.Io.Dir.cwd().createFile(io, args[2], .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        defer file.close(io);
        try file.setLength(io, 4 * 1024 * 1024);
        try boot(io, images, file, "WISP_WROTE");
        for (1..boots) |_| try boot(io, images, file, "WISP_RESTORED");
    } else {
        for (0..boots) |_| try boot(io, images, null, "WISP_READY");
    }
}

fn boot(io: std.Io, images: Vm.Images, file: ?std.Io.File, expected: []const u8) !void {
    const start = std.Io.Clock.awake.now(io);
    const vm = try Vm.init(std.heap.page_allocator, images);
    var disk: ?wisp.FileDisk = null;
    const result = run(io, vm, file, &disk, expected);
    // Join workers before releasing their backing storage, including on failure.
    const stopped = vm.deinit();
    var flushes: u64 = 0;
    if (disk) |*d| {
        flushes = d.device.flush_count;
        try d.deinit();
    }
    try stopped;
    try result;
    if (std.mem.eql(u8, expected, "WISP_WROTE") and flushes == 0) return error.MissingFlush;
    const elapsed = start.durationTo(std.Io.Clock.awake.now(io));
    std.log.info("{s} cpus={d} ram_mib={d} lifecycle_ms={d}", .{
        expected, images.cpu_count, images.ram_mib, elapsed.toMilliseconds(),
    });
    if (boots > 2) try reportMemory();
}

// macOS 27.2 SDK mach/task_info.h. Sample after teardown, in the same
// process, so repeated boots expose accumulated mappings or resident RAM.
fn reportMemory() !void {
    const c = std.c;
    var info: c.mach_task_basic_info = undefined;
    var count = c.MACH.TASK.BASIC.INFO_COUNT;
    const status = c.task_info(c.mach_task_self(), c.MACH.TASK.BASIC.INFO, @ptrCast(&info), &count);
    if (status != 0 or count != c.MACH.TASK.BASIC.INFO_COUNT) return error.TaskInfo;
    std.log.info("resident_bytes={d} virtual_bytes={d}", .{ info.resident_size, info.virtual_size });
}

fn run(io: std.Io, vm: *Vm, file: ?std.Io.File, disk: *?wisp.FileDisk, expected: []const u8) !void {
    if (file) |f| disk.* = try wisp.FileDisk.init(io, vm, f);
    try vm.start(io, .{ .block = if (disk.*) |*d| &d.device else null });
    // An exit count alone cannot bound a guest stuck inside hv_vcpu_run.
    var timer = try io.concurrent(watchdog, .{ io, vm });
    defer timer.cancel(io);
    var board = wisp.Board{};
    var line: [32]u8 = undefined;
    var len: usize = 0;
    var ready = false;
    for (0..1_000_000) |_| switch (try vm.next()) {
        .progress => continue,
        .power_off => {
            if (!ready) return error.MissingGuestMarker;
            return;
        },
        .mmio => |op| {
            const result = try board.access(vm, op);
            try vm.complete(result.value);
            const byte = result.tx orelse continue;
            if (byte == '\n') {
                if (std.mem.eql(u8, line[0..len], expected)) ready = true;
                len = 0;
            } else if (byte != '\r' and len < line.len) {
                line[len] = byte;
                len += 1;
            }
        },
    };
    return error.ExitBudgetExceeded;
}

fn watchdog(io: std.Io, vm: *Vm) void {
    std.Io.sleep(io, .fromSeconds(10), .awake) catch return;
    vm.requestStop();
}
