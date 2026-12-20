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
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const managed = self.environ.getPosix("DOCKER_HOST") == null and self.environ.getPosix("BUILDX_BUILDER") == null and self.builder == null;
    const c = @import("c");
    var lease: i32 = -1;
    defer if (lease >= 0) {
        _ = c.close(lease);
    };
    const prefix: []const Str = if (managed) blk: {
        const home = self.environ.getPosix("HOME") orelse return error.MissingHome;
        const lock = try std.fmt.allocPrintSentinel(a, "{s}/.wick/build.lock", .{home}, 0);
        lease = c.open(lock.ptr, c.O_CREAT | c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
        if (lease < 0 or c.flock(lease, c.LOCK_SH | c.LOCK_NB) != 0) return error.BuilderLease;
        _ = try @import("../runtime/local.zig").manage(a, self.environ, .builder);
        break :blk &.{ "/usr/bin/env", try std.fmt.allocPrint(a, "DOCKER_HOST={s}", .{self.host}), try std.fmt.allocPrint(a, "BUILDX_CONFIG={s}/.wick/buildx", .{home}), "docker-buildx", @tagName(command), "--builder", builder };
    } else &.{
        "docker", "--host", self.host, "buildx", @tagName(command), "--builder", builder,
    };
    var argv: [7 + 258]Str = undefined;
    if (args.len > argv.len - prefix.len) return error.TooManyArguments;
    @memcpy(argv[0..prefix.len], prefix);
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

// Buildx owns Bake evaluation, including inheritance, HCL expressions and
// secret providers. Forward argv intact and never inject --load here.
pub fn cli(a: std.mem.Allocator, env: std.process.Environ, args: []const [:0]const u8) !void {
    const op = std.meta.stringToEnum(enum { build, bake, version, imagetools }, args[0]) orelse return error.UnsupportedBuildxCommand;
    const docker = @import("../runtime/docker.zig");
    switch (op) {
        .version, .imagetools => return docker.external(a, env, "docker-buildx", args),
        .build, .bake => {},
    }
    const options = try a.alloc(Str, args.len - 1);
    for (args[1..], options) |arg, *slot| slot.* = arg;
    if (op == .bake and printOnly(options)) return docker.external(a, env, "docker-buildx", args);
    const host = env.getPosix("DOCKER_HOST") orelse try @import("../runtime/local.zig").manage(a, env, .start);
    const builder = Buildx{ .host = host, .environ = env };
    try builder.run(if (op == .build) .build else .bake, options, null);
}

fn printOnly(args: []const Str) bool {
    // Only bypass engine startup for unambiguous local preview syntax.
    var preview = false;
    var value = false;
    for (args) |arg| {
        if (value) {
            value = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--print")) {
            preview = true;
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--file") or std.mem.eql(u8, arg, "--set") or std.mem.eql(u8, arg, "--builder")) {
            value = true;
        } else if (std.mem.startsWith(u8, arg, "-")) return false;
    }
    return preview and !value;
}

test "Bake preview respects option boundaries" {
    try std.testing.expect(printOnly(&.{ "-f", "file.hcl", "--print", "target" }));
    try std.testing.expect(!printOnly(&.{ "-f", "--print" }));
    try std.testing.expect(!printOnly(&.{ "--print", "--print=false" }));
    try std.testing.expect(!printOnly(&.{ "--", "--print" }));
}
