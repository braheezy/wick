// Buildx v0.39.1 commands/{build,bake}.go and build/opt.go. The client
// owns the BuildKit session, including its file and environment providers.
// Only the exported Docker image is transferred through the Engine API.
const std = @import("std");
const Str = []const u8;
const profiles = @import("profiles.zig");
const Buildx = @This();

host: Str,
environ: std.process.Environ,
check: bool = false,
eager: ?*@import("../compose/eager.zig") = null,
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
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try @import("solve.zig").run(a, self, command, original, input);
}

fn managedHost(a: std.mem.Allocator, env: std.process.Environ) !Str {
    const home = env.getPosix("HOME") orelse return error.MissingHome;
    return std.fmt.allocPrint(a, "unix://{s}/.wick/docker.sock", .{home});
}

// Start the worker only after local planning and preview have finished.
pub fn start(self: Buildx, a: std.mem.Allocator, command: profiles.Command) !void {
    const env = self.environ;
    const local = @import("../runtime/local.zig");
    if (env.getPosix("BUILDKIT_HOST") != null) {
        if (command == .bake and env.getPosix("DOCKER_HOST") == null) {
            _ = try local.manage(a, env, .start);
        }
        return;
    }
    if (!std.mem.eql(u8, self.host, try managedHost(a, env))) return error.ExpectedManagedBuilder;
    _ = try local.manage(a, env, .builder);
}

pub fn cli(a: std.mem.Allocator, env: std.process.Environ, args: []const [:0]const u8) !void {
    if (args.len == 0) return error.MissingCommand;
    if (std.mem.eql(u8, args[0], "version")) return @import("../client.zig").writeAll(1, "wick buildx " ++ @import("release").version ++ "\n");
    if (std.mem.eql(u8, args[0], "imagetools")) {
        const argv = try a.alloc(Str, args.len);
        for (args, argv) |v, *dest| dest.* = v;
        return @import("../runtime/registry.zig").run(a, env, "", argv);
    }
    const command_name = if (std.mem.eql(u8, args[0], "b")) "build" else args[0];
    const command = std.meta.stringToEnum(profiles.Command, command_name) orelse
        return error.UnsupportedBuildxCommand;
    const options = try a.alloc(Str, args.len - 1);
    for (args[1..], options) |arg, *slot| slot.* = arg;
    try profiles.validate(command, options);
    const host = env.getPosix("DOCKER_HOST") orelse if (command == .bake)
        try managedHost(a, env)
    else
        try @import("../runtime/local.zig").manage(a, env, .start);
    const builder = Buildx{ .host = host, .environ = env };
    // The original wick-native instance has default-load=true. A bare
    // context has no tag for the engine to import. Keep it in BuildKit.
    if (command == .build and options.len == 1 and !std.mem.startsWith(u8, options[0], "-") and
        env.getPosix("DOCKER_HOST") == null and env.getPosix("BUILDX_BUILDER") == null)
        return builder.run(.build, &.{ "--output=type=cacheonly", options[0] }, null);
    try builder.run(command, options, null);
}
