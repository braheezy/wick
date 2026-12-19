// Buildx v0.39.1 commands/{build,bake}.go and build/opt.go. The client
// owns the BuildKit session, including its file and environment providers.
// Only the exported Docker image is transferred through the Engine API.
const std = @import("std");
const Str = []const u8;
const Buildx = @This();

host: Str,
environ: std.process.Environ,
builder: ?Str = null,
directory: ?Str = null,

pub fn build(self: Buildx, args: []const [:0]const u8) !void {
    if (args.len == 0) return error.ExpectedBuildContext;
    var argv: [258]Str = undefined;
    if (args.len > argv.len - 1) return error.TooManyArguments;
    argv[0] = "--load";
    for (args, 1..) |arg, i| argv[i] = arg;
    try self.run(.build, argv[0 .. args.len + 1], null);
}

pub fn run(
    self: Buildx,
    command: enum { build, bake },
    args: []const Str,
    input: ?Str,
) !void {
    const builder = self.builder orelse
        self.environ.getPosix("BUILDX_BUILDER") orelse "wick-native";
    if (builder.len == 0 or builder[0] == '-') return error.InvalidBuilder;
    const prefix = [_]Str{
        "docker", "--host", self.host, "buildx", @tagName(command), "--builder", builder,
    };
    var argv: [prefix.len + 258]Str = undefined;
    if (args.len > argv.len - prefix.len) return error.TooManyArguments;
    @memcpy(argv[0..prefix.len], &prefix);
    @memcpy(argv[prefix.len..][0..args.len], args);

    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = self.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{
        .cwd = if (self.directory) |path| .{ .path = path } else .inherit,
        .argv = argv[0 .. prefix.len + args.len],
        .stdin = if (input == null) .inherit else .pipe,
    });
    defer child.kill(io);
    if (input) |bytes| {
        try child.stdin.?.writeStreamingAll(io, bytes);
        child.stdin.?.close(io);
        child.stdin = null;
    }
    if (!(try child.wait(io)).success()) return error.BuildFailed;
}
