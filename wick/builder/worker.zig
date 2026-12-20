// Buildx v0.39.1 store/store.go local instance selection. All names share a worker.
const std = @import("std");
const c = @import("c");
const u = @import("../runtime/util.zig");
const Str = u.Str;
const profiles = @import("profiles.zig");
const native = profiles.native;
const eq = u.eq;
const Worker = @This();
a: u.A,
io: std.Io,
dir: Str,
current: Str,
ctl: Str,
endpoint: Str,
lock: i32,

pub fn init(a: u.A, io: std.Io, env: std.process.Environ, cmd: profiles.Command) !Worker {
    const home = env.getPosix("HOME") orelse return error.MissingHome;
    const root = try u.fmt(a, "{s}/.wick", .{home});
    const dir = try u.fmt(a, "{s}/buildx/instances", .{root});
    _ = try u.cwd.createDirPathStatus(io, dir, .fromMode(0o700));
    const path = try std.fmt.allocPrintSentinel(a, "{s}/build.lock", .{root}, 0);
    const lock = c.open(path.ptr, c.O_RDWR | c.O_CREAT | c.O_NOFOLLOW | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (lock < 0) return error.BuilderLease;
    errdefer _ = c.close(lock);
    const mode: c_int = switch (cmd) {
        .create, .rm, .use => c.LOCK_EX,
        else => c.LOCK_SH,
    };
    if (c.flock(lock, mode | c.LOCK_NB) != 0) return error.BuilderLease;
    const exe = try std.process.executablePathAlloc(io, a);
    const bundled = try u.fmt(a, "{s}/../libexec/buildctl", .{std.fs.path.dirname(exe) orelse return error.InvalidPrefix});
    const ctl = if (u.cwd.access(io, bundled, .{})) |_| bundled else |_| "buildctl";
    return .{ .a = a, .io = io, .lock = lock, .dir = dir, .ctl = ctl, .current = try u.fmt(a, "{s}/buildx/selected", .{root}), .endpoint = env.getPosix("BUILDKIT_HOST") orelse try u.fmt(a, "unix://{s}/buildkit.sock", .{root}) };
}
pub fn deinit(w: Worker) void {
    _ = c.close(w.lock);
}
fn file(w: Worker, name: Str) !Str {
    if (!profiles.valid(name)) return error.InvalidBuilder;
    return u.fmt(w.a, "{s}/{s}", .{ w.dir, name });
}
fn exists(w: Worker, name: Str) !bool {
    if (eq(u8, name, native)) return true;
    u.cwd.access(w.io, try w.file(name), .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}
fn selected(w: Worker) !Str {
    const data = u.read(w.a, w.io, w.current, 4096) catch |err| blk: {
        if (err != error.FileNotFound) return err;
        const old = try u.fmt(w.a, "{s}/../current", .{w.dir});
        const json = u.read(w.a, w.io, old, 4096) catch |e| switch (e) {
            error.FileNotFound => return native,
            else => return e,
        };
        break :blk try u.field(try u.parse(w.a, json), "Name");
    };
    const name = std.mem.trim(u8, data, " \r\n");
    return if (try w.exists(name)) name else native;
}
pub fn select(w: Worker, cmd: profiles.Command, preferred: ?Str, args: []const Str) !Str {
    const active = try w.selected();
    if (cmd == .create) {
        const opts = try profiles.Create.parse(args);
        try u.write(w.io, try w.file(opts.name), "", false);
        if (opts.use) try u.write(w.io, w.current, opts.name, true);
        try u.line(w.a, opts.name);
        return opts.name;
    }
    var name = preferred orelse active;
    if (cmd == .use or cmd == .rm) name = args[0];
    if (cmd == .inspect) for (args) |arg| {
        if (!eq(u8, arg, "--bootstrap")) name = arg;
    };
    if (!try w.exists(name)) return error.UnknownBuilder;
    switch (cmd) {
        .use => try u.write(w.io, w.current, name, true),
        .rm => {
            if (eq(u8, name, native)) return error.ProtectedBuilder;
            try u.cwd.deleteFile(w.io, try w.file(name));
            if (eq(u8, name, active)) try u.write(w.io, w.current, native, true);
        },
        .inspect => {
            try u.line(w.a, try u.fmt(w.a, "Name: {s}\nDriver: remote\nEndpoint: {s}", .{ name, w.endpoint }));
            try u.run(w.io, &.{ w.ctl, "--addr", w.endpoint, "debug", "workers" }, null);
        },
        .ls => {
            const dir = try u.cwd.openDir(w.io, w.dir, .{ .iterate = true });
            defer dir.close(w.io);
            try w.print(native, active);
            var it = dir.iterate();
            for (0..4096) |_| {
                const entry = try it.next(w.io) orelse return name;
                if (entry.kind == .file and !eq(u8, entry.name, native)) try w.print(entry.name, active);
            }
            return error.TooManyBuilders;
        },
        else => {},
    }
    return name;
}
fn print(w: Worker, name: Str, active: Str) !void {
    try u.line(w.a, try u.fmt(w.a, "{s} {s} remote {s}", .{ name, if (eq(u8, name, active)) "*" else "", w.endpoint }));
}
