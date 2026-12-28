// macOS SDK sys/file.h, libproc.h. The per-user lock serializes startup
// and shutdown. A PID alone never authorizes signalling another process.
const std = @import("std");
const c = @import("c");
const client = @import("../client.zig");
const provision = @import("../builder/provision.zig");
const Str = []const u8;
const Z = [:0]const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
extern "c" fn mkdir(path: [*:0]const u8, mode: u16) c_int;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;

pub const Command = enum { autostart, config, start, stop, restart, status, logs, doctor, socket, setup, builder };
fn fmt(a: Allocator, comptime format: Str, args: anytype) !Z {
    return std.fmt.allocPrintSentinel(a, format, args, 0);
}

pub fn privateDir(path: Z) !void {
    if (mkdir(path, 0o700) != 0 and std.c._errno().* != c.EEXIST) return error.CreateState;
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (fd < 0) return error.OpenState;
    defer _ = c.close(fd);
    // SAFETY: fstat initializes st before the short-circuited checks.
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0 or st.uid != c.getuid() or st.mode & 0o077 != 0)
        return error.ExpectedPrivateWickDirectory;
}

const State = struct {
    a: Allocator,
    io: std.Io,
    root: Z,
    prefix: Str,
    host: Z,
    project: ?Z = null,

    fn path(s: State, suffix: Str) !Z {
        return fmt(s.a, "{s}/{s}", .{ s.root, suffix });
    }

    fn tool(s: State, suffix: Str) !Z {
        return fmt(s.a, "{s}/{s}", .{ s.prefix, suffix });
    }

    const Helper = struct { id: i32, previous: bool };

    fn helper(s: State, name: Str) !?Helper {
        var buf: [32]u8 = undefined;
        const file = try s.path(try fmt(s.a, "{s}.pid", .{name}));
        const text = std.Io.Dir.cwd().readFile(s.io, file, &buf) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const id = try std.fmt.parseInt(i32, text, 10);
        if (id <= 1) return error.InvalidPid;
        var exe: [c.PROC_PIDPATHINFO_MAXSIZE]u8 = undefined;
        const n = c.proc_pidpath(id, &exe, exe.len);
        if (n <= 0) {
            const err = std.c._errno().*;
            if (err == c.ESRCH) return null;
            if (err != c.ENOENT) return error.UnknownProcess;
            return s.verifyHelper(.{ .id = id, .previous = true }, name);
        }
        const current = exe[0..@intCast(n)];
        if (!eq(u8, std.fs.path.basename(current), name)) return null;
        const dir = std.fs.path.dirname(current) orelse return null;
        if (!eq(u8, std.fs.path.basename(dir), "libexec")) return null;
        if (c.getpgid(id) != id) return null;
        const prefix = std.fs.path.dirname(dir) orelse return null;
        if (!eq(u8, prefix, s.prefix)) return s.verifyHelper(.{ .id = id, .previous = true }, name);
        return .{ .id = id, .previous = false };
    }

    // macOS libproc.h and sys/proc_info.h, PROC_PIDTBSDINFO and PROC_PIDFDVNODEINFO.
    // Homebrew can unlink the executable while the process is serving containers.
    // Verify the same-user group leader and the private log opened by spawn.
    // The process name or the saved PID alone cannot authorize a signal.
    fn verifyHelper(s: State, process: Helper, name: Str) !?Helper {
        const id = process.id;
        // SAFETY: only read a full record returned by proc_pidinfo.
        var info: c.struct_proc_bsdinfo = undefined;
        const size = @sizeOf(@TypeOf(info));
        if (c.proc_pidinfo(id, c.PROC_PIDTBSDINFO, 0, &info, size) != size) {
            if (std.c._errno().* == c.ESRCH) return null;
            return error.UnverifiedWickHelper;
        }
        if (info.pbi_pid != id or info.pbi_pgid != id) return null;
        if (info.pbi_uid != c.getuid() or info.pbi_ruid != c.getuid()) return null;
        if (!eq(u8, std.mem.sliceTo(&info.pbi_comm, 0), name)) return null;
        const log = try fmt(s.a, "{s}/{s}.log", .{ s.root, name });
        // SAFETY: fstatat initializes the metadata on success.
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(c.AT_FDCWD, log.ptr, &st, c.AT_SYMLINK_NOFOLLOW) != 0 or
            !std.c.S.ISREG(st.mode) or st.uid != c.getuid()) return error.UnverifiedWickHelper;
        // SAFETY: only read a full vnode record returned by proc_pidfdinfo.
        var fd: c.struct_vnode_fdinfo = undefined;
        const len = @sizeOf(@TypeOf(fd));
        if (c.proc_pidfdinfo(id, c.STDERR_FILENO, c.PROC_PIDFDVNODEINFO, &fd, len) != len) {
            if (std.c._errno().* == c.ESRCH) return null;
            return error.UnverifiedWickHelper;
        }
        const log_stat = fd.pvi.vi_stat;
        if (log_stat.vst_ino != st.ino or log_stat.vst_dev != @as(u32, @bitCast(st.dev))) {
            return error.UnverifiedWickHelper;
        }
        return process;
    }

    fn stop(s: State, name: Str) !void {
        const process = try s.helper(name) orelse return;
        // Even this installation can be serving a different HOME.
        if (!process.previous and try s.verifyHelper(process, name) == null) return;
        if (std.c.kill(process.id, .TERM) != 0) {
            if (std.c._errno().* == c.ESRCH) return;
            return error.StopFailed;
        }
        for (0..300) |_| {
            // File descriptors can close before exit. Wait for the PID to
            // disappear before handing the disk to a replacement VM.
            if (std.c.kill(process.id, @fromBackingInt(@intCast(0))) != 0) {
                if (std.c._errno().* == c.ESRCH) return;
                return error.StopFailed;
            }
            try std.Io.sleep(s.io, .fromMilliseconds(50), .awake);
        }
        return error.StopTimeout;
    }

    fn spawn(s: State, name: Str, args: []const Str) !void {
        const log = try s.path(try fmt(s.a, "{s}.log", .{name}));
        const fd = c.open(log.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_NOFOLLOW | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return error.OpenLog;
        defer _ = c.close(fd);
        const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
        var child = try std.process.spawn(s.io, .{ .argv = args, .cwd = .{ .path = s.root }, .pgid = 0, .stdin = .ignore, .stdout = .{ .file = file }, .stderr = .{ .file = file } });
        errdefer child.kill(s.io);
        const pid_file = try s.path(try fmt(s.a, "{s}.pid", .{name}));
        try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = pid_file, .data = try fmt(s.a, "{d}", .{child.id.?}) });
    }

    fn idle(s: State) !bool {
        return c.access((try s.path("engine.idle")).ptr, c.F_OK) == 0;
    }

    fn configureEngine(s: State, args: []const Z) !void {
        const running = try s.helper("wick-engine") != null;
        try @import("Settings.zig").configure(s.io, s.root, args, if (running) s.host[7..] else null);
    }

    fn engine(s: State) !void {
        const running = try s.helper("wick-engine") != null;
        if (running and s.project != null) return error.RestartForProjectChange;
        const task = if (!running) @import("../progress/report.zig").start("engine", "Wick", 1) else null;
        errdefer if (task) |t| t.fail(error.EngineStartupFailed);
        if (!running) {
            const exe = try s.tool("libexec/wick-engine");
            const image = try s.tool("share/wick/Image");
            if (c.access(exe.ptr, c.X_OK) != 0 or c.access(image.ptr, c.R_OK) != 0) return error.RuntimeNotInstalled;
            const store = try s.path("store");
            const stage = try s.path("stage");
            try privateDir(stage);
            try privateDir(store);
            const disk = try s.path("volumes.ext4");
            if (c.access(disk.ptr, c.F_OK) != 0) {
                const dir = try std.Io.Dir.openDirAbsolute(s.io, s.root, .{ .follow_symlinks = false });
                defer dir.close(s.io);
                const settings = try @import("Settings.zig").read(s.io, dir);
                try @import("disk.zig").create(s.io, .cwd(), disk, .{ .size_mib = @as(u32, settings.volume_disk_gib) * 1024 });
            }
            try s.clearSocket("docker.sock");
            // A killed helper can leave a stale marker. The launch lock and
            // socket check exclude another live managed listener here.
            std.Io.Dir.cwd().deleteFile(s.io, try s.path("engine.idle")) catch |err| {
                if (err != error.FileNotFound) return err;
            };
            const volume = try fmt(s.a, "volumes={s}", .{disk});
            const images = try fmt(s.a, "store={s}", .{store});
            const base = [_]Str{ exe, stage, image, "slots=32", volume, "managed" };
            if (s.project) |project| {
                try s.spawn("wick-engine", &(base ++ [_]Str{ project, images }));
            } else try s.spawn("wick-engine", &(base ++ [_]Str{images}));
        }
        for (0..200) |_| {
            @import("../compose/execute.zig").verifyEngine(s.host) catch |err| {
                if (err != error.ConnectionFailed) return err;
                if (try s.helper("wick-engine") == null) return error.EngineExited;
                try std.Io.sleep(s.io, .fromMilliseconds(50), .awake);
                continue;
            };
            if (task) |t| t.done();
            return;
        }
        return error.EngineNotReady;
    }

    fn builder(s: State) !void {
        const socket = try s.path("buildkit.sock");
        const disk = try s.path("cache.ext4");
        const image = try s.tool("share/wick/builder.Image");
        const config = try s.path("buildx");
        const launch = try s.helper("wick-builder") == null;
        const progress = @import("../progress/report.zig");
        const task = if (launch and progress.rich()) progress.start("engine", "BuildKit", 1) else null;
        errdefer if (task) |t| t.fail(error.BuilderStartupFailed);
        if (launch) {
            const exe = try s.tool("libexec/wick-builder");
            if (c.access(image.ptr, c.R_OK) != 0) return error.MissingBuilderKernel;
            if (c.access(disk.ptr, c.F_OK) != 0) {
                try progress.builderStatus("Preparing the local BuildKit cache");
                try provision.run(s.io, &.{disk});
            } else if (c.access((try s.path("cache.ext4.qemu-x86_64")).ptr, c.F_OK) != 0) {
                try progress.builderStatus("Preparing AMD64 build support");
                try provision.run(s.io, &.{ disk, "--add-amd64-emulator" });
            }
            try s.clearSocket("buildkit.sock");
            try s.spawn("wick-builder", &.{ exe, image, disk, socket });
        }
        for (0..200) |_| {
            if (c.access(socket.ptr, c.F_OK) == 0) break;
            if (try s.helper("wick-builder") == null) return error.BuilderExited;
            try std.Io.sleep(s.io, .fromMilliseconds(50), .awake);
        } else return error.BuilderNotReady;
        try privateDir(config);
        if (task) |t| t.done();
    }

    fn clearSocket(s: State, name: Str) !void {
        const socket = try s.path(name);
        var addr = std.mem.zeroes(c.struct_sockaddr_un);
        addr.sun_family = c.AF_UNIX;
        addr.sun_len = @sizeOf(@TypeOf(addr));
        if (socket.len >= addr.sun_path.len) return error.SocketPathTooLong;
        @memcpy(addr.sun_path[0..socket.len], socket);
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        defer _ = c.close(fd);
        if (c.connect(fd, @ptrCast(&addr), addr.sun_len) == 0) return error.SocketInUse;
        const err = std.c._errno().*;
        if (err == c.ENOENT) return;
        if (err != c.ECONNREFUSED) return error.SocketInUse;
        // SAFETY: fstatat initializes info before any field is read.
        var info: std.c.Stat = undefined;
        if (std.c.fstatat(c.AT_FDCWD, socket.ptr, &info, c.AT_SYMLINK_NOFOLLOW) != 0 or !std.c.S.ISSOCK(info.mode) or info.uid != c.getuid()) return error.SocketInUse;
        if (c.unlink(socket.ptr) != 0) return error.SocketInUse;
    }
};

pub fn manage(a: Allocator, env: std.process.Environ, cmd: Command) !Str {
    return command(a, env, cmd, &.{});
}

pub fn command(a: Allocator, env: std.process.Environ, cmd: Command, args: []const Z) !Str {
    var threaded = std.Io.Threaded.init(a, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    const home = env.getPosix("HOME") orelse return error.MissingHome;
    if (!std.fs.path.isAbsolute(home)) return error.InvalidHome;
    if (cmd == .autostart) {
        try @import("autostart.zig").configure(io, a, home, args);
        return "";
    }
    const root = try fmt(a, "{s}/.wick", .{home});
    const exe = try std.process.executablePathAlloc(io, a);
    const prefix = std.fs.path.dirname(std.fs.path.dirname(exe) orelse return error.InvalidPrefix) orelse return error.InvalidPrefix;
    const host = try fmt(a, "unix://{s}/docker.sock", .{root});
    if (host.len - 7 >= 104) return error.SocketPathTooLong;
    var s = State{ .a = a, .io = io, .prefix = prefix, .root = root, .host = host };
    if ((cmd == .start or cmd == .restart) and args.len != 0) s.project = try grant(a, root, args);
    if (cmd == .status or cmd == .doctor) return status(s, cmd);
    if (cmd == .socket) {
        try client.writeAll(1, try fmt(a, "{s}\n", .{host}));
        return host;
    }
    if (cmd == .logs) {
        try @import("engine_log.zig").show(io, try s.path("wick-engine.log"));
        return host;
    }
    try privateDir(root);
    const lock = c.open((try s.path("launch.lock")).ptr, c.O_CREAT | c.O_RDWR | c.O_CLOEXEC | c.O_NOFOLLOW, @as(c_uint, 0o600));
    if (lock < 0) return error.OpenLock;
    defer _ = c.close(lock);
    for (0..600) |_| {
        if (flock(lock, c.LOCK_EX | c.LOCK_NB) == 0) break;
        if (std.c._errno().* != c.EWOULDBLOCK) return error.LockFailed;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    } else return error.EngineBusy;
    if (cmd == .config) {
        try s.configureEngine(args);
        return host;
    }
    if (cmd == .restart or cmd == .stop) {
        try s.stop("wick-engine");
        try s.stop("wick-builder");
        if (cmd == .stop) return host;
    }
    if (cmd == .setup) {
        try s.engine();
        const registry = @import("registry.zig");
        const config = try registry.load(a, io, env);
        if (try config.matchesEngine("wick", host)) {
            try client.writeAll(1, "wick\n");
        } else {
            const endpoint = try fmt(a, "host={s}", .{host});
            registry.run(a, env, host, &.{ "context", "create", "wick", "--docker", endpoint }) catch |err| switch (err) {
                error.PathAlreadyExists => return error.WickContextConflict,
                else => return err,
            };
        }
        return host;
    }
    try s.engine();
    if (cmd == .builder) try s.builder();
    return host;
}

fn grant(a: Allocator, root: Str, args: []const Z) !Z {
    if (args.len != 2 or (!eq(u8, args[0], "--project-ro") and !eq(u8, args[0], "--project-rw"))) return error.ExpectedProjectDirectory;
    const real = c.realpath(args[1].ptr, null) orelse return error.InvalidProject;
    defer c.free(real);
    const path = std.mem.span(real);
    if (path.len <= 1 or within(path, root) or within(root, path)) return error.InvalidProject;
    return fmt(a, "{s}={s}", .{ args[0][2..], path });
}

fn within(child: Str, parent: Str) bool {
    const suffix = std.mem.cutPrefix(u8, child, parent) orelse return false;
    return suffix.len == 0 or suffix[0] == '/';
}

const Settings = @import("Settings.zig");

fn configured(s: State) !Settings {
    const dir = std.Io.Dir.openDirAbsolute(s.io, s.root, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(s.io);
    return Settings.read(s.io, dir);
}

fn processLine(out: *std.Io.Writer, label: Str, state: Str, helper: ?State.Helper) !void {
    try out.print("{s:<12}{s}", .{ label, state });
    if (helper) |h| {
        try out.print(" (PID {d})", .{h.id});
        if (h.previous) try out.writeAll("  update pending");
    }
    try out.writeByte('\n');
}

fn summary(s: State, engine: ?State.Helper, state: Str) !void {
    const builder = try s.helper("wick-builder");
    var buf: [1024]u8 = @splat(0);
    var out = std.Io.Writer.fixed(&buf);
    try processLine(&out, "Engine", state, engine);
    try processLine(&out, "Builder", if (builder == null) "stopped" else "running", builder);
    try out.print("Socket      {s}\n", .{s.host});
    // Saved settings may differ from a live VM until its next boot.
    if (configured(s)) |cfg| {
        try out.print("VM defaults {d} vCPU, {d} GiB RAM, {d} GiB root, {d} GiB volumes\n", .{
            cfg.cpus, cfg.memory_gib, cfg.root_disk_gib, cfg.volume_disk_gib,
        });
        if (cfg.idle_seconds == 0) {
            try out.writeAll("Idle timer  disabled\n");
        } else {
            try out.print("Idle timer  {d}s\n", .{cfg.idle_seconds});
        }
    } else |err| {
        try out.print("VM defaults unavailable ({s})\n", .{@errorName(err)});
    }
    try client.writeAll(1, out.buffered());
}

fn status(s: State, cmd: Command) !Str {
    const host = s.host;
    const a = s.a;
    const prefix = s.prefix;
    // Status polling must not count as client activity and pin an idle VM.
    const engine = try s.helper("wick-engine");
    const sleeping = engine != null and try s.idle();
    const active = engine != null and !sleeping and c.access(host[7..].ptr, c.F_OK) == 0;
    if (cmd == .status) {
        const state: Str = if (engine == null) "stopped" else if (sleeping) "idle" else if (active) "running" else "socket unavailable";
        try summary(s, engine, state);
        return host;
    }
    std.debug.assert(cmd == .doctor);
    if (active) try @import("../compose/execute.zig").verifyEngine(host);
    try client.writeAll(1, if (active) "running\n" else "stopped\n");
    if (sleeping) try client.writeAll(1, "Idle VM. A Docker connection will start it.\n");
    if (active and engine.?.previous) {
        try client.writeAll(1, "Engine update pending until idle shutdown or wick engine restart.\n");
    }
    try client.writeAll(1, try fmt(a, "runtime {s}\nsocket {s}\n", .{ prefix, host }));
    for ([_]Str{
        "libexec/wick-engine",
        "share/wick/Image",
        "libexec/wick-builder",
        "share/wick/builder.Image",
    }) |file| {
        if (c.access((try s.tool(file)).ptr, c.R_OK) != 0) return error.RuntimeNotInstalled;
    }
    return host;
}
