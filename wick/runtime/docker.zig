// Continue to use Docker's flag handling for subcommands without a native
// client. Only explicit engine commands can reach this path.
const std = @import("std");
const Str = []const u8;
pub const Command = enum {
    attach,
    container,
    cp,
    create,
    diff,
    events,
    exec,
    @"export",
    history,
    image,
    images,
    import,
    info,
    inspect,
    kill,
    load,
    logs,
    network,
    pause,
    port,
    ps,
    pull,
    push,
    rename,
    restart,
    rm,
    rmi,
    run,
    save,
    start,
    stats,
    stop,
    system,
    tag,
    top,
    unpause,
    version,
    volume,
    wait,
};

pub fn supports(name: Str) bool {
    return std.meta.stringToEnum(Command, name) != null;
}

// Keep the small foreground path native. Let Docker handle the rest of
// run's grammar, including detached and interactive sessions.
pub fn nativeRun(args: []const [:0]const u8) bool {
    var remove = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--rm")) {
            remove = true;
        } else if (std.mem.eql(u8, arg, "--secret")) {
            return true;
        } else if (std.mem.eql(u8, arg, "--network") and i + 1 < args.len and std.mem.eql(u8, args[i + 1], "none")) {
            i += 1;
        } else if (std.mem.eql(u8, arg, "--network=none")) {
            continue;
        } else return remove and !std.mem.startsWith(u8, arg, "-");
    }
    return true;
}

pub fn run(a: std.mem.Allocator, env: std.process.Environ, args: []const [:0]const u8) !void {
    const host = env.getPosix("DOCKER_HOST") orelse try @import("local.zig").manage(a, env, .start);
    if (!std.mem.startsWith(u8, host, "unix:///")) return error.ExpectedWickSocket;
    const argv = try a.alloc(Str, args.len + 3);
    argv[0] = "docker";
    argv[1] = "--host";
    argv[2] = host;
    for (args, argv[3..]) |arg, *slot| slot.* = arg;
    return invoke(a, env, argv);
}

pub fn offline(name: Str) bool {
    return std.meta.stringToEnum(enum { context, login, logout }, name) != null;
}

pub fn external(a: std.mem.Allocator, env: std.process.Environ, binary: Str, args: []const [:0]const u8) !void {
    const argv = try a.alloc(Str, args.len + 1);
    argv[0] = binary;
    for (args, argv[1..]) |arg, *slot| slot.* = arg;
    return invoke(a, env, argv);
}

fn invoke(a: std.mem.Allocator, env: std.process.Environ, argv: []const Str) !void {
    var threaded = std.Io.Threaded.init(a, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = argv });
    defer child.kill(io);
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| std.process.exit(code),
        else => return error.DockerInterrupted,
    }
}

test "native foreground run preserves option-like command arguments" {
    try std.testing.expect(nativeRun(&.{ "--rm", "alpine", "echo", "-d" }));
    try std.testing.expect(!nativeRun(&.{ "--rm", "-d", "alpine" }));
    try std.testing.expect(!nativeRun(&.{"alpine"}));
    try std.testing.expect(!supports("context"));
}

pub fn helpRequest(args: []const [:0]const u8) bool {
    if (!supports(args[0])) return false;
    if (args.len == 2) return @import("../cli/help.zig").flag(args[1]);
    if (args.len != 3 or !@import("../cli/help.zig").flag(args[2])) return false;
    return std.meta.stringToEnum(enum { container, image, network, system, volume }, args[0]) != null;
}

test "container arguments are not client help" {
    try std.testing.expect(!helpRequest(&.{ "run", "alpine", "--help" }));
    try std.testing.expect(helpRequest(&.{ "image", "inspect", "--help" }));
}

// Docker CLI 29.10.2 cli/command/registry/login.go, loginWithRegistry.
// Force the CLI's client-side HTTPS fallback. Never submit credentials to
// the daemon behind a user's unrelated active Docker context.
pub fn login(a: std.mem.Allocator, env: std.process.Environ, args: []const [:0]const u8) !void {
    const argv = try a.alloc(Str, args.len + 3);
    argv[0] = "docker";
    argv[1] = "--host";
    argv[2] = "unix:///dev/null";
    for (args, argv[3..]) |arg, *slot| slot.* = arg;
    return invoke(a, env, argv);
}

// Let Docker resolve auths, credsStore and credHelpers in the invoking
// user's environment. Never expose the secret in arguments or stdout.
pub fn pull(path: Str, image: Str, env: std.process.Environ) !void {
    var buffer: [256]u8 = undefined;
    const host = try std.fmt.bufPrint(&buffer, "unix://{s}", .{path});
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "docker", "--host", host, "pull", "--quiet", image },
        .stdin = .ignore,
        .stdout = .ignore,
    });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.RegistryPullFailed;
}
