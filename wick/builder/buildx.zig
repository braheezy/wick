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
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = self.environ;
    const home = env.getPosix("HOME") orelse return error.MissingHome;
    const host = try std.fmt.allocPrint(a, "unix://{s}/.wick/docker.sock", .{home});
    if (!std.mem.eql(u8, self.host, host) and env.getPosix("BUILDKIT_HOST") == null) return error.ExpectedManagedBuilder;
    const preview = command == .bake and printOnly(original);
    if (!preview and env.getPosix("BUILDKIT_HOST") == null) _ = try @import("../runtime/local.zig").manage(a, env, .builder);
    const argv = try a.alloc(Str, original.len + 2);
    argv[0] = @tagName(command);
    argv[1] = self.builder orelse env.getPosix("BUILDX_BUILDER") orelse "";
    @memcpy(argv[2..], original);
    try @import("../runtime/helper.zig").run(a, env, "solve", self.host, argv, self.directory, input);
}

pub fn cli(a: std.mem.Allocator, env: std.process.Environ, args: []const [:0]const u8) !void {
    if (args.len == 0) return error.MissingCommand;
    if (std.mem.eql(u8, args[0], "version")) return @import("../client.zig").writeAll(1, "wick buildx " ++ @import("release").version ++ "\n");
    if (std.mem.eql(u8, args[0], "imagetools")) {
        const argv = try a.alloc(Str, args.len);
        for (args, argv) |v, *dest| dest.* = v;
        return @import("../runtime/helper.zig").run(a, env, "registry", "", argv, null, null);
    }
    const command = std.meta.stringToEnum(profiles.Command, args[0]) orelse return error.UnsupportedBuildxCommand;
    const options = try a.alloc(Str, args.len - 1);
    for (args[1..], options) |arg, *slot| slot.* = arg;
    if (command == .bake and printOnly(options)) {
        const host = try std.fmt.allocPrint(a, "unix://{s}/.wick/docker.sock", .{env.getPosix("HOME") orelse return error.MissingHome});
        return (Buildx{ .host = host, .environ = env }).run(.bake, options, null);
    }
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
