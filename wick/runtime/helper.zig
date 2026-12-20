// Launch only Wick-owned modules installed beside the VM helpers.
const std = @import("std");
const Str = []const u8;
pub fn run(a: std.mem.Allocator, env: std.process.Environ, module: Str, host: Str, args: []const Str, cwd: ?Str, input: ?Str) !void {
    var threaded = std.Io.Threaded.init(a, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    const exe = try std.process.executablePathAlloc(io, a);
    const prefix = std.fs.path.dirname(std.fs.path.dirname(exe) orelse return error.InvalidPrefix) orelse return error.InvalidPrefix;
    const argv = try a.alloc(Str, args.len + 4);
    argv[0] = "/opt/homebrew/bin/python3";
    argv[1] = "-I";
    argv[2] = try std.fmt.allocPrint(a, "{s}/libexec/{s}.py", .{ prefix, module });
    argv[3] = host;
    @memcpy(argv[4..], args);
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = if (cwd) |dir| .{ .path = dir } else .inherit, .stdin = if (input == null) .inherit else .pipe });
    defer child.kill(io);
    if (input) |bytes| {
        try child.stdin.?.writeStreamingAll(io, bytes);
        child.stdin.?.close(io);
        child.stdin = null;
    }
    if (!(try child.wait(io)).success()) return error.CommandFailed;
}
