// Disposable Ubuntu arm64 Git 2.43.0. Linux v6.8 arm64 clone, dup3, execve, wait4.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Hash = std.crypto.hash.sha2.Sha256;

const installVerified = @import("assembly.zig").installVerified;

fn install(io: Io, root: Io.Dir) !void {
    try installVerified(
        io,
        root,
        "git",
        "/git",
        4003072,
        "aa6540695d076182256dd6e96c8b302e4d56381e3000bbfd5c71bbdfe94a4942",
    );
    try installVerified(
        io,
        root,
        "ld-linux-aarch64.so.1",
        "/ld-linux-aarch64.so.1",
        203968,
        "393384096ffa869e1be20d2f91fdf08dfadb9f3e531dfe724085d8501d3f85d9",
    );
    try installVerified(
        io,
        root,
        "libc.so.6",
        "/libc.so.6",
        1722920,
        "fe5966a43e068ad7cb389c3affa069f4ee6f296e07d7ccc0398a23cfde4f0b7e",
    );
    try installVerified(
        io,
        root,
        "libpcre2-8.so.0",
        "/libpcre2-8.so.0",
        592328,
        "aa4e91ff910dbb8e40472ed4fcaaeebfef19ad13fe925d9ed8e22e87d45ce13b",
    );
    try installVerified(
        io,
        root,
        "libz.so.1",
        "/libz.so.1",
        133272,
        "170380b4e7ab28ec86eb090b48df90f84089392cb72fecd5067e5b7a4dc5239f",
    );
}

fn copy(io: Io, src: Io.Dir, dst: Io.Dir, path: []const u8) !void {
    var buf: [32769]u8 = undefined;
    const file = try src.openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const n = try file.readPositionalAll(io, &buf, 0);
    if (n == buf.len) return error.Oversize;
    try dst.writeFile(io, .{ .sub_path = path, .data = buf[0..n] });
}

fn mirror(io: Io, src: Io.Dir, dst: Io.Dir, remaining: *usize, depth: usize) !void {
    if (depth > 6) return error.TooDeep;
    var it = src.iterate();
    while (try it.next(io)) |entry| {
        if (remaining.* == 0) return error.TooManyFiles;
        remaining.* -= 1;
        switch (entry.kind) {
            .file => try copy(io, src, dst, entry.name),
            .directory => {
                try dst.createDir(io, entry.name, .default_dir);
                const from = try src.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer from.close(io);
                const to = try dst.openDir(io, entry.name, .{});
                defer to.close(io);
                try mirror(io, from, to, remaining, depth + 1);
            },
            else => return error.UnsupportedEntry,
        }
    }
}

const Op = enum { tracked, walk, status };
const Args = [*:null]const ?[*:0]const u8;
fn execute(repo: [*:0]const u8, op: Op) !void {
    // Only the disposable mount can have a different uid from guest PID 1.
    const base = .{
        "/ld-linux-aarch64.so.1", "--library-path",           "/",  "/git",
        "-c",                     "safe.directory=/mnt/repo", "-C", repo,
    };
    const argv: Args = switch (op) {
        .tracked => &(base ++ .{ "ls-files", "--cached", "-z", null }),
        .walk => &(base ++ .{ "ls-files", "--others", "-z", null }),
        .status => &(base ++ .{
            "status", "--porcelain=v1", "--untracked-files=all", "-z", null,
        }),
    };
    const pid = linux.syscall5(.clone, @as(u32, @backingInt(linux.SIG.CHLD)), 0, 0, 0, 0);
    if (pid > std.math.maxInt(i32)) return error.Clone;
    if (pid == 0) {
        const fd = linux.openat(linux.AT.FDCWD, "/result", .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .NOFOLLOW = true,
        }, 0o600);
        if (fd > std.math.maxInt(i32)) std.process.exit(125);
        if (linux.dup3(@intCast(fd), 1, 0) != 1) std.process.exit(126);
        if (linux.dup3(@intCast(fd), 2, 0) != 2) std.process.exit(126);
        if (linux.close(@intCast(fd)) != 0) std.process.exit(126);
        _ = linux.execve("/ld-linux-aarch64.so.1", argv, &.{
            "GIT_OPTIONAL_LOCKS=0",                                    "GIT_CONFIG_NOSYSTEM=1", "HOME=/nonexistent",
            if (op == .walk) "GIT_INDEX_FILE=/absent" else "LC_ALL=C",
        });
        std.process.exit(127);
    }
    var status: i32 = 0;
    if (linux.wait4(@intCast(pid), &status, 0, null) != pid or status != 0) return error.Git;
}

fn measure(io: Io, log: Io.File, repo: [*:0]const u8, op: Op) !void {
    var buf: [8192]u8 = undefined;
    try log.writeStreamingAll(io, "cycle repo begin\n");
    execute(repo, op) catch |err| {
        const msg = try Io.Dir.cwd().readFile(io, "/result", &buf);
        try log.writeStreamingAll(io, msg[0..@min(128, msg.len)]);
        return err;
    };
    var key: [32]u8 = undefined;
    Hash.hash(try Io.Dir.cwd().readFile(io, "/result", &buf), &key, .{});
    var line: [112]u8 = undefined;
    const result = try std.fmt.bufPrint(&line, "cycle repo {s} {x}\n", .{ @tagName(op), &key });
    try log.writeStreamingAll(io, result);
}

pub fn run(io: Io, log: Io.File, root: Io.Dir, signal: Io.File, local: bool) !void {
    try log.writeStreamingAll(io, "cycle repo setup\n");
    try install(io, root);
    const source = try root.openDir(io, "repo", .{ .iterate = true, .follow_symlinks = false });
    defer source.close(io);
    try Io.Dir.cwd().createDir(io, "/local", .default_dir);
    const dst = try Io.Dir.openDirAbsolute(io, "/local", .{});
    defer dst.close(io);
    if (local) {
        var remaining: usize = 512;
        try mirror(io, source, dst, &remaining, 0);
    }
    try log.writeStreamingAll(io, "cycle repo ready\n");
    const repo = if (local) "/local" else "/mnt/repo";
    for (0..2) |phase| {
        if (phase == 1) {
            try log.writeStreamingAll(io, "cycle repo edit\n");
            try @import("journal.zig").wait(io, signal, 1);
            if (local) {
                try copy(io, source, dst, ".git/index");
                try copy(io, source, dst, "p0/a00");
                try copy(io, source, dst, "p1/new");
                try dst.deleteFile(io, "p2/a02");
                try dst.rename("p3/a03", dst, "p3/moved", io);
            }
        }
        for (0..11) |_| {
            try measure(io, log, repo, .walk);
            try measure(io, log, repo, .status);
        }
        try measure(io, log, repo, .tracked);
    }
}
