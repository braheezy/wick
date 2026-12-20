// Buildx v0.39.1 commands/{build,bake}.go and build/opt.go. The client
// owns the BuildKit session, including its file and environment providers.
// Only the exported Docker image is transferred through the Engine API.
const std = @import("std");
const Str = []const u8;
const profiles = @import("profiles.zig");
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
    command: profiles.Command,
    original: []const Str,
    input: ?Str,
) !void {
    var args = original;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = self.environ.getPosix("HOME") orelse return error.MissingHome;
    const explicit = self.builder orelse self.environ.getPosix("BUILDX_BUILDER");
    const builder = explicit orelse profiles.native;
    if (builder.len == 0 or builder[0] == '-') return error.InvalidBuilder;
    const local_host = try std.fmt.allocPrint(a, "unix://{s}/.wick/docker.sock", .{home});
    const managed = std.mem.eql(u8, self.host, local_host) and
        (explicit == null or std.mem.eql(u8, builder, profiles.native) or try profiles.exists(a, home, builder));
    const control = command != .build and command != .bake;
    if (control and !managed) return error.ExpectedManagedBuilder;
    const c = @import("c");
    var lease: i32 = -1;
    defer if (lease >= 0) {
        _ = c.close(lease);
    };
    const prefix: []const Str = if (managed) blk: {
        const lock = try std.fmt.allocPrintSentinel(a, "{s}/.wick/build.lock", .{home}, 0);
        lease = c.open(lock.ptr, c.O_CREAT | c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
        const mutation = command == .create or command == .use or command == .rm;
        const mode: c_int = if (mutation) c.LOCK_EX else c.LOCK_SH;
        if (lease < 0 or c.flock(lease, mode | c.LOCK_NB) != 0) return error.BuilderLease;
        if (command == .create) args = try (try profiles.Create.parse(original)).arguments(a, home);
        _ = try @import("../runtime/local.zig").manage(a, self.environ, .builder);
        const env_host = try std.fmt.allocPrint(a, "DOCKER_HOST={s}", .{self.host});
        const config = try std.fmt.allocPrint(a, "BUILDX_CONFIG={s}/.wick/buildx", .{home});
        if (self.builder != null) break :blk &.{ "/usr/bin/env", env_host, config, "docker-buildx", @tagName(command), "--builder", builder };
        break :blk &.{ "/usr/bin/env", env_host, config, "docker-buildx", @tagName(command) };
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
    const docker = @import("../runtime/docker.zig");
    if (std.mem.eql(u8, args[0], "version") or std.mem.eql(u8, args[0], "imagetools"))
        return docker.external(a, env, "docker-buildx", args);
    const command = std.meta.stringToEnum(profiles.Command, args[0]) orelse return error.UnsupportedBuildxCommand;
    const options = try a.alloc(Str, args.len - 1);
    for (args[1..], options) |arg, *slot| slot.* = arg;
    if (command == .bake and printOnly(options)) return docker.external(a, env, "docker-buildx", args);
    try profiles.validate(command, options);
    const host = env.getPosix("DOCKER_HOST") orelse try @import("../runtime/local.zig").manage(a, env, .start);
    const builder = Buildx{ .host = host, .environ = env };
    // The original wick-native instance has default-load=true. A bare
    // context has no tag for the engine to import. Keep it in BuildKit.
    if (command == .build and options.len == 1 and !std.mem.startsWith(u8, options[0], "-") and
        env.getPosix("DOCKER_HOST") == null and env.getPosix("BUILDX_BUILDER") == null)
        return builder.run(.build, &.{ "--output=type=cacheonly", options[0] }, null);
    try builder.run(command, options, null);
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
