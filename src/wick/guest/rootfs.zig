// OCI Image Spec v1.1.1 layer.md (whiteouts) and config.md. Linux v6.8
// mount(2), chroot(2), prctl(PR_SET_NO_NEW_PRIVS) and execve(2).
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const launch = @import("../container/launch.zig");
const Str = []const u8;
const runtime = @import("../container/runtime_secrets.zig");
const workdir = @import("workdir.zig");

pub fn safe(name: Str) !void {
    var parts = std.mem.splitScalar(u8, name, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 255 or depth >= 48) return error.BadPath;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.BadPath;
        if (std.mem.indexOfScalar(u8, part, 0) != null) return error.BadPath;
        depth += 1;
    }
}

// Never traverse a link from a previous entry, even within the private root.
fn parent(io: Io, root: Io.Dir, path: Str) !Io.Dir {
    return walkParent(io, root, path, true);
}

pub fn walkParent(io: Io, root: Io.Dir, path: Str, create: bool) !Io.Dir {
    var dir = try root.openDir(io, ".", .{});
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (parts.peek() == null) break;
        const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch |err| blk: {
            if (!create or err != error.FileNotFound) return err;
            try dir.createDir(io, part, .default_dir);
            break :blk try dir.openDir(io, part, .{ .follow_symlinks = false });
        };
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn remove(io: Io, root: Io.Dir, path: Str) !void {
    const base = std.fs.path.basename(path);
    const opaque_dir = std.mem.eql(u8, base, ".wh..wh..opq");
    const victim = if (opaque_dir) std.fs.path.dirname(path) orelse {
        const dir = try root.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        for (0..32768) |_| {
            var it = dir.iterate();
            const entry = try it.next(io) orelse break;
            try dir.deleteTree(io, entry.name);
        } else return error.TooManyEntries;
        return;
    } else base[4..];
    try safe(victim);
    if (opaque_dir) {
        const dir = try parent(io, root, victim);
        defer dir.close(io);
        const name = std.fs.path.basename(victim);
        try dir.deleteTree(io, name);
        try dir.createDir(io, name, .default_dir);
    } else {
        const dir = try parent(io, root, path);
        defer dir.close(io);
        try dir.deleteTree(io, victim);
    }
}

// POSIX.1-2017 pax, ustar header typeflag 1. Zig 0.17 tar.Iterator
// checks the checksum and size before reporting TarUnsupportedHeader.
// Accept only zero-length links with a validated target.
fn hardLink(
    io: Io,
    root: Io.Dir,
    header: *const [512]u8,
    extended_target: ?Str,
    whiteouts: bool,
) !void {
    if (header[156] != '1' or header[345] != 0) return error.TarUnsupportedHeader;
    for (header[124..136]) |c| {
        if (c != 0 and c != '0' and c != ' ') return error.BadLink;
    }
    const path = linkPath(header[0..100]);
    const target = extended_target orelse linkPath(header[157..257]);
    try safe(path);
    try safe(target);
    const name = std.fs.path.basename(path);
    if (std.mem.startsWith(u8, name, ".wh.")) return error.InvalidWhiteout;
    if (std.mem.eql(u8, path, target)) return error.BadLink;
    if (whiteouts) return;

    // The extractor is the sole writer. Walk both sides without following
    // symlinks and require an already materialized regular file.
    const src = try parent(io, root, target);
    defer src.close(io);
    const base = std.fs.path.basename(target);
    const stat = try src.statFile(io, base, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.BadLink;
    const dst = try parent(io, root, path);
    defer dst.close(io);
    try dst.deleteTree(io, name);
    try src.hardLink(base, dst, name, io, .{ .follow_symlinks = false });
}

fn linkPath(field: Str) Str {
    const value = std.mem.sliceTo(field, 0);
    return if (std.mem.startsWith(u8, value, "./")) value[2..] else value;
}

// Only sibling insertions can share a walk. A different parent, hard link
// or end of pass drops the descriptor before an ancestor can be replaced.
const Parent = struct {
    dir: ?Io.Dir = null,
    bytes: [1024]u8 = undefined,
    len: usize = 0,

    fn close(self: *Parent, io: Io) void {
        if (self.dir) |dir| dir.close(io);
        self.dir = null;
    }

    fn get(self: *Parent, io: Io, root: Io.Dir, path: Str) !Io.Dir {
        const prefix = std.fs.path.dirname(path) orelse "";
        if (prefix.len > self.bytes.len) return error.BadPath;
        if (self.dir) |dir| {
            if (std.mem.eql(u8, self.bytes[0..self.len], prefix)) return dir;
            self.close(io);
        }
        const dir = try parent(io, root, path);
        self.dir = dir;
        self.len = prefix.len;
        @memcpy(self.bytes[0..self.len], prefix);
        return dir;
    }
};

// A separate positional reader per pass. Only bytes inside this record
// enter the hash, including data skipped by the whiteout pass and tar padding.
const Layer = struct {
    io: Io,
    file: Io.File,
    offset: u64,
    left: usize,
    meter: ?*Meter = null,
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    reader: Io.Reader,

    fn stream(reader: *Io.Reader, out: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Layer = @alignCast(@fieldParentPtr("reader", reader));
        if (self.left == 0) return error.EndOfStream;
        var buffer: [64 * 1024]u8 = undefined;
        const bytes = limit.slice(buffer[0..@min(buffer.len, self.left)]);
        const n = self.file.readPositionalAll(self.io, bytes, self.offset) catch return error.ReadFailed;
        if (n != bytes.len) return error.ReadFailed;
        self.hash.update(bytes);
        try out.writeAll(bytes);
        self.offset += n;
        self.left -= n;
        if (self.meter) |meter| meter.advance(n);
        return n;
    }

    fn remaining(self: *const Layer) usize {
        return self.left + self.reader.bufferedLen();
    }

    fn verify(self: *Layer, expected: Str) !void {
        _ = try self.reader.discardRemaining();
        if (self.remaining() != 0) return error.ShortRecord;
        const hex = std.fmt.bytesToHex(self.hash.finalResult(), .lower);
        if (!std.mem.startsWith(u8, expected, "sha256:") or
            !std.mem.eql(u8, expected[7..], &hex)) return error.DiffMismatch;
    }
};

// POSIX.1-2017 pax extended header records. Iterator.next validates the
// headers but discards PAX attributes on unsupported hard links. Recover
// the optional linkpath alongside timestamps. Reject unhandled overrides.
fn paxTarget(prefix: Str) !?Str {
    if (prefix.len < 1024 or prefix[156] != 'x') return error.TarUnsupportedHeader;
    const field = std.mem.trim(u8, prefix[124..136], " \x00");
    const size = std.fmt.parseInt(usize, field, 8) catch return error.BadLink;
    if (size == 0 or size > prefix.len - 512 or std.mem.alignForward(usize, size, 512) != prefix.len - 512)
        return error.BadLink;
    return linkAttributes(prefix[512..][0..size]);
}

fn linkAttributes(data: Str) !?Str {
    var remaining = data;
    var target: ?Str = null;
    while (remaining.len != 0) {
        const split = std.mem.findScalar(u8, remaining, ' ') orelse return error.BadLink;
        const length = std.fmt.parseInt(usize, remaining[0..split], 10) catch return error.BadLink;
        if (length <= split + 2 or length > remaining.len or remaining[length - 1] != '\n')
            return error.BadLink;
        const attribute = remaining[split + 1 .. length - 1];
        remaining = remaining[length..];
        if (std.mem.indexOfAny(u8, attribute, "\x00\n") != null) return error.BadLink;
        if (std.mem.cutPrefix(u8, attribute, "linkpath=")) |value| {
            if (target != null or value.len == 0 or value.len > 1024) return error.BadLink;
            target = std.mem.cutPrefix(u8, value, "./") orelse value;
            continue;
        }
        // Wick does not restore timestamps. Keep using the tar header's
        // link name when these are the only extended attributes.
        if (!std.mem.startsWith(u8, attribute, "mtime=") and
            !std.mem.startsWith(u8, attribute, "atime=") and
            !std.mem.startsWith(u8, attribute, "ctime=")) return error.BadLink;
    }
    return target;
}

fn applyLink(layer: *Layer, root: Io.Dir, header: *const [512]u8, span: u64, whiteouts: bool) !void {
    if (span == 512) return hardLink(layer.io, root, header, null, whiteouts);
    var buffer: [2048]u8 = undefined;
    if (span < 512 or span > buffer.len + 512 or header[156] != '1') return error.TarUnsupportedHeader;
    const prefix = buffer[0..@intCast(span - 512)];
    const end = layer.offset - layer.reader.bufferedLen();
    if (try layer.file.readPositionalAll(layer.io, prefix, end - span) != prefix.len) return error.ShortRecord;
    try hardLink(layer.io, root, header, try paxTarget(prefix), whiteouts);
}

fn apply(io: Io, root: Io.Dir, layer: *Layer, whiteouts: bool) !void {
    var cached: Parent = .{};
    defer cached.close(io);
    var name_buf: [1024]u8 = undefined;
    var link_buf: [1024]u8 = undefined;
    var it = std.tar.Iterator.init(&layer.reader, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    // Every entry consumes at least a 512-byte header. Allow one final EOF read.
    for (0..layer.remaining() / 512 + 1) |_| {
        const skipped = it.unread_file_bytes +| it.padding;
        const before = layer.remaining();
        const item = (it.next() catch |err| {
            if (err != error.TarUnsupportedHeader) return err;
            const consumed = before - layer.remaining();
            if (consumed < skipped) return err;
            cached.close(io);
            try applyLink(layer, root, &it.header_buffer, consumed - skipped, whiteouts);
            continue;
        }) orelse return;
        var path = std.mem.trimEnd(u8, item.name, "/");
        if (std.mem.startsWith(u8, path, "./")) path = path[2..];
        if (item.kind == .directory and std.mem.eql(u8, path, ".")) continue;
        try safe(path);
        const name = std.fs.path.basename(path);
        if (std.mem.startsWith(u8, name, ".wh.")) {
            if (item.kind != .file or item.size != 0) return error.InvalidWhiteout;
            if (whiteouts) try remove(io, root, path);
            continue;
        }
        if (whiteouts) continue;
        const dir = try cached.get(io, root, path);
        const perms = Io.File.Permissions.fromMode(@intCast(item.mode & 0o1777));
        if (item.kind == .directory) {
            dir.createDir(io, name, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
            const child = try dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
            defer child.close(io);
            try workdir.layerOwner(child.handle, &it.header_buffer);
            try child.setPermissions(io, perms);
            continue;
        }
        if (item.kind == .sym_link) {
            if (std.mem.indexOfScalar(u8, item.link_name, 0) != null) return error.BadLink;
            dir.symLink(io, item.link_name, name, .{}) catch |err| {
                if (err != error.PathAlreadyExists) return err;
                try dir.deleteTree(io, name);
                try dir.symLink(io, item.link_name, name, .{});
            };
            continue;
        }
        const file = dir.createFile(io, name, .{ .exclusive = true }) catch |err| blk: {
            if (err != error.PathAlreadyExists) return err;
            try dir.deleteTree(io, name);
            break :blk try dir.createFile(io, name, .{ .exclusive = true });
        };
        defer file.close(io);
        var writer = file.writer(io, &.{});
        try it.streamRemaining(item, &writer.interface);
        try writer.interface.flush();
        try workdir.layerOwner(file.handle, &it.header_buffer);
        try file.setPermissions(io, perms);
    }
    return error.TooManyEntries;
}

fn recordSize(io: Io, file: Io.File, offset: *u64, limit: usize) !usize {
    var header: launch.Length = @splat(0);
    if (try file.readPositionalAll(io, &header, offset.*) != header.len) return error.ShortRecord;
    const size = std.mem.readInt(u64, &header, .little);
    if (size == 0 or size > limit) return error.InvalidLength;
    const data = try std.math.add(u64, offset.*, header.len);
    if (size > std.math.maxInt(u64) - data) return error.InvalidLength;
    offset.* = data;
    return size;
}

// Read the WICKIMG2 header and settings in one VirtioFS request when
// possible. Layers may follow immediately. Their positional cursor must
// advance only by the validated prefix, even if this read spans a layer.
fn readSettings(io: Io, file: Io.File, buf: *launch.LaunchPrefix) !Str {
    const header = launch.settings_offset;
    const n = try file.readPositional(io, &.{buf}, 0);
    if (n < header and try file.readPositionalAll(io, buf[n..header], n) != header - n)
        return error.ShortRecord;
    if (!std.mem.eql(u8, buf[0..launch.magic.len], launch.magic)) return error.InvalidMagic;
    const size = std.mem.readInt(u64, buf[launch.magic.len..header], .little);
    if (size == 0 or size > launch.settings_max) return error.InvalidLength;
    const end = header + size;
    const have = @max(n, header);
    if (have < end and try file.readPositionalAll(io, buf[have..end], have) != end - have)
        return error.ShortRecord;
    return buf[header..end];
}

fn terminated(a: std.mem.Allocator, s: Str) ![:0]const u8 {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidArgument;
    return a.dupeSentinel(u8, s, 0);
}

const identity = @import("../container/identity.zig");

// Linux 6.12.121 fs/pipe.c get_pipe_inode and fs/proc/fd.c. Reopening
// /proc/self/fd/{1,2} checks pipe permissions again after setuid. Only
// transfer the launcher's anonymous output pipes, never a PTY or /dev/null.
fn outputOwners(ids: identity.Ids) !void {
    for ([_]i32{ 1, 2 }) |fd| {
        var stat: linux.Statx = std.mem.zeroes(linux.Statx);
        if (linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stat) != 0)
            return error.OutputStat;
        if (!linux.S.ISFIFO(stat.mode)) continue;
        if (linux.fchown(fd, ids.uid, ids.gid) != 0) return error.OutputOwner;
    }
}

fn execute(
    a: std.mem.Allocator,
    settings: launch.Settings,
    ids: identity.Ids,
    saved: ?*LaunchRecord,
    mode: @import("isolation.zig").IdentityMode,
) !noreturn {
    var argv: [32:null]?[*:0]const u8 = @splat(null);
    var env: [65:null]?[*:0]const u8 = @splat(null);
    if (settings.argv.len == 0 or settings.argv.len > argv.len or settings.env.len >= env.len)
        return error.InvalidArguments;
    for (settings.argv, 0..) |arg, i| argv[i] = try terminated(a, arg);
    var path: Str = "/usr/local/bin:/usr/bin:/bin";
    var has_hostname = false;
    for (settings.env, 0..) |entry, i| {
        env[i] = try terminated(a, entry);
        if (std.mem.startsWith(u8, entry, "HOSTNAME=")) has_hostname = true;
        if (std.mem.startsWith(u8, entry, "PATH=")) path = entry[5..];
    }
    var hostname_env: ["HOSTNAME=".len + 64 + 1]u8 = @splat(0);
    if (!has_hostname and settings.hostname.len != 0) {
        const entry = try std.fmt.bufPrintSentinel(&hostname_env, "HOSTNAME={s}", .{settings.hostname}, 0);
        env[settings.env.len] = entry.ptr;
    }
    try outputOwners(ids);
    const storage = @import("../container/mount.zig").initStorage(settings.mounts);
    try @import("isolation.zig").restrict(ids, mode, settings.image_init, settings.cap_add, storage);
    if (linux.chdir(try terminated(a, settings.cwd)) != 0) return error.BadWorkingDirectory;
    if (saved) |slot| {
        slot.timing = if (settings.probe) |cfg| try @import("../container/health.zig").Timing.init(cfg) else null;
        slot.monitored = settings.monitor != null;
        slot.prepared = true;
    }
    errdefer if (saved) |slot| {
        slot.prepared = false;
    };
    const command = settings.argv[0];
    if (std.mem.indexOfScalar(u8, command, '/') != null) {
        _ = linux.execve(argv[0].?, &argv, &env);
    } else {
        var dirs = std.mem.splitScalar(u8, path, ':');
        for (0..64) |_| {
            const dir = dirs.next() orelse break;
            if (dir.len == 0 or dir[0] != '/') continue;
            var buf: [4096]u8 = undefined;
            const full = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, command }, 0);
            _ = linux.execve(full, &argv, &env);
        }
    }
    if (saved) |slot| slot.prepared = false;
    std.process.exit(127);
}

// Linux 6.12.121 fs/proc/root.c. Mount only after clone created the
// container PID and mount namespaces. No image code runs before masking.
fn processes(io: Io, root: Io.Dir) !void {
    try @import("system_view.zig").mount(io, root);
}

// Linux v6.12 Documentation/admin-guide/devices.txt, character major 1.
// Leave NODEV on the image. Only this private tmpfs contains device nodes.
// No image process runs between checking the mountpoint and mounting it.
fn devices(io: Io, root: Io.Dir) !void {
    root.createDir(io, "dev", .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    const target = try root.openDir(io, "dev", .{ .follow_symlinks = false, .iterate = true });
    target.close(io);
    const flags = linux.MS.NOSUID | linux.MS.NOEXEC;
    if (linux.mount("tmpfs", "/dev", "tmpfs", flags, @intFromPtr("size=64k,nr_inodes=16,mode=0755")) != 0)
        return error.DeviceMount;
    // A separate Docker-sized POSIX shared memory filesystem per mount namespace.
    try root.createDir(io, "dev/shm", .default_dir);
    if (linux.mount("tmpfs", "/dev/shm", "tmpfs", flags | linux.MS.NODEV, @intFromPtr("size=64m,mode=1777")) != 0)
        return error.SharedMemoryMount;
    const nodes = [_]struct { path: [:0]const u8, minor: u8 }{
        .{ .path = "/dev/null", .minor = 3 },
        .{ .path = "/dev/zero", .minor = 5 },
        .{ .path = "/dev/random", .minor = 8 },
        .{ .path = "/dev/urandom", .minor = 9 },
    };
    const mask = linux.syscall1(.umask, 0);
    defer _ = linux.syscall1(.umask, mask);
    // Linux Documentation/admin-guide/devices.txt, major 5 minor 0.
    if (linux.mknodat(linux.AT.FDCWD, "/dev/tty", linux.S.IFCHR | 0o666, 5 << 8) != 0)
        return error.DeviceNode;
    for (nodes) |node| {
        const dev = @as(linux.dev_t, 1 << 8) | node.minor;
        if (linux.mknodat(linux.AT.FDCWD, node.path.ptr, linux.S.IFCHR | 0o666, dev) != 0)
            return error.DeviceNode;
    }
    if (linux.symlinkat("/proc/self/fd", linux.AT.FDCWD, "/dev/fd") != 0) return error.DeviceLink;
    inline for (.{ "stdin", "stdout", "stderr" }, 0..) |name, fd| {
        const target_path = std.fmt.comptimePrint("/proc/self/fd/{d}", .{fd});
        if (linux.symlinkat(target_path, linux.AT.FDCWD, "/dev/" ++ name) != 0) return error.DeviceLink;
    }
}

// Linux v6.12.121 Documentation/filesystems/overlayfs.rst. PID 1 owns
// one bounded lower per slot. Only a new launcher on an idle slot may
// invalidate it. The upper and work directories die with the namespace.
const slots = @import("../transport/slots.zig");
const bases = slots.paths("/bases/base", true, "");
const trees = slots.paths("/bases/base", true, "/tree");
const overlays = slots.paths("lowerdir=/bases/base", true, "/tree,upperdir=/mnt/upper,workdir=/mnt/work");
const archives = slots.paths("/image/src/" ++ launch.archive, false, "");
const launches = slots.paths("/image/src/" ++ launch.path, false, "");
var budget = launch.Budget.forGuest(false);

fn rootOptions(comptime mode: []const u8) [:0]const u8 {
    const suffix = ",nr_inodes=32768,mode=" ++ mode;
    if (budget.archive == launch.Budget.forGuest(true).archive) return "size=384m" ++ suffix;
    if (budget.archive == launch.Budget.compact.archive) return "size=136m" ++ suffix;
    return "size=72m" ++ suffix;
}
const flags_root = linux.MS.NODEV | linux.MS.NOSUID;

var disk_roots = false;

fn rootDiskSize(path: [*:0]const u8) !u8 {
    const fd = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);
    if (fd > std.math.maxInt(i32)) return error.OpenRootDevice;
    defer _ = linux.close(@intCast(fd));
    var bytes: [512]u8 = undefined;
    if (linux.read(@intCast(fd), &bytes, bytes.len) != bytes.len) return error.ReadRootDevice;
    if (!std.mem.startsWith(u8, &bytes, launch.root_disk_magic)) return 0;
    const gib = bytes[launch.root_disk_magic.len];
    if (gib == 0 or gib > launch.root_disk_max_gib) return error.InvalidRootDisk;
    @import("../volumes/volume_guest.zig").target_gib = bytes[launch.root_disk_magic.len + 1];
    return gib;
}

// Linux v6.12.121 fs/namespace.c. Probe both devices before mounting
// either. Never assign named volumes by the order of asynchronous probes.
pub fn mountRoots() ![*:0]const u8 {
    const first = "/dev/vda";
    const second = "/dev/vdb";
    const a = try rootDiskSize(first);
    if (linux.faccessat(linux.AT.FDCWD, second, linux.F_OK, 0) != 0) {
        if (a != 0) return error.MissingVolumeDevice;
        return first;
    }
    const b = try rootDiskSize(second);
    if ((a == 0) == (b == 0)) return error.AmbiguousRootDevice;
    budget = .disk(@max(a, b));
    if (linux.mkdirat(linux.AT.FDCWD, "/bases", 0o700) != 0) return error.BaseDirectory;
    if (linux.mount(if (a != 0) first else second, "/bases", "ext4", flags_root, 0) != 0)
        return error.RootDiskMount;
    try @import("../volumes/volume_guest.zig").readSize(if (a != 0) second else first);
    disk_roots = true;
    return if (a != 0) second else first;
}

pub fn unmountRoots() !void {
    if (disk_roots and linux.umount2("/bases", 0) != 0) return error.RootDiskBusy;
}

// Set by PID 1 before cloning launchers. Children inherit the session bound.
var base_count: u8 = 0;

pub fn initBases(count: u16) !void {
    std.debug.assert(count > 0 and count <= slots.max);
    if (!disk_roots and linux.mkdirat(linux.AT.FDCWD, "/bases", 0o700) != 0) return error.BaseDirectory;
    if (!disk_roots) budget = .forSession(@import("diagnostics").ram_mib, count);
    base_count = @intCast(@min(count, slots.base_max));
    for (bases[0..base_count]) |path| {
        if (linux.mkdirat(linux.AT.FDCWD, path.ptr, 0o700) != 0) return error.BaseDirectory;
        if (disk_roots) continue;
        if (linux.mount("tmpfs", path.ptr, "tmpfs", flags_root, @intFromPtr(rootOptions("0700").ptr)) != 0)
            return error.BaseMount;
    }
}

// One sample per ~3% of the unpacked tar payload. Only the apply pass
// advances. Reserve the last sample until both passes verify every layer.
// Linux v6.12.121 socket.h, MSG_DONTWAIT and MSG_NOSIGNAL. Telemetry
// may be dropped and never consumes a reply on the setup socket.
const Meter = struct {
    fd: i32 = -1,
    total: u64 = 0,
    current: u64 = 0,
    next: u64 = 0,

    fn socket(saved: ?*LaunchRecord, setup: ?i32) ?i32 {
        const record_ptr = saved orelse return null;
        return if (record_ptr.extraction) setup else null;
    }

    fn init(io: Io, file: Io.File, layers: usize, setup: ?i32) Meter {
        const fd = setup orelse return .{};
        const stat = file.stat(io) catch return .{};
        const total = stat.size -| layers * @sizeOf(launch.Length);
        if (total == 0 or total > std.math.maxInt(u48)) return .{};
        var meter = Meter{ .fd = fd, .total = total };
        meter.publish();
        return meter;
    }

    fn advance(self: *Meter, n: usize) void {
        self.current +|= n;
        if (self.current >= self.next and self.current < self.total) self.publish();
    }

    fn publish(self: *Meter) void {
        const wire = @import("../transport/extraction.zig");
        const packet = wire.packet(@intCast(self.current), @intCast(self.total));
        _ = linux.sendto(self.fd, &packet, packet.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        self.next = self.current + @divCeil(self.total, wire.intervals);
    }
};

fn extract(io: Io, file: Io.File, offset: *u64, settings: launch.Settings, setup: ?i32) !void {
    var meter = Meter.init(io, file, settings.layers, setup);
    const root = Io.Dir.cwd();
    var remaining = budget.archive;
    for (0..settings.layers) |i| {
        const size = try recordSize(io, file, offset, @min(remaining, budget.layer));
        remaining -= size;
        var buffer: [64 * 1024]u8 = undefined;
        for ([_]bool{ true, false }) |whiteouts| {
            var layer = Layer{
                .io = io,
                .file = file,
                .offset = offset.*,
                .left = size,
                .meter = if (whiteouts or meter.fd < 0) null else &meter,
                .reader = .{ .vtable = &.{ .stream = Layer.stream }, .buffer = &buffer, .seek = 0, .end = 0 },
            };
            try apply(io, root, &layer, whiteouts);
            if (settings.base) |base| try layer.verify(base.diff_ids[i]);
        }
        offset.* += size;
    }
    if (meter.fd >= 0 and meter.current == meter.total) meter.publish();
}

fn archive(io: Io, base_index: u8) !Io.File {
    const path = archives[base_index];
    return Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
}

fn enter(path: [*:0]const u8) !void {
    if (linux.chroot(path) != 0 or linux.chdir("/") != 0) return error.ChrootFailed;
}

fn populate(io: Io, base_index: u8, settings: launch.Settings, setup: ?i32) !void {
    const file = try archive(io, base_index);
    defer file.close(io);
    try enter(trees[base_index].ptr);
    var offset: u64 = 0;
    try extract(io, file, &offset, settings, setup);
}

fn ensureBase(io: Io, base_index: u8, settings: launch.Settings, setup: ?i32) !void {
    const path = bases[base_index];
    const dir = try Io.Dir.openDirAbsolute(io, path, .{
        .follow_symlinks = false,
        .iterate = true,
    });
    defer dir.close(io);
    // Linux v6.12.121 fs/locks.c, flock(2), include/uapi/asm-generic/fcntl.h.
    // Launchers race on a cold digest. Lock the stable base directory, never the
    // replaceable marker. The extractor inherits the lock through clone, so
    // a killed launcher cannot leave a second writer racing the first.
    if (linux.flock(dir.handle, std.posix.LOCK.EX) != 0) return error.BaseLock;
    var buf: [65]u8 = undefined;
    const manifest = settings.base.?.manifest;
    const saved = dir.readFile(io, "ready", &buf) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    if (std.mem.eql(u8, saved, manifest)) return;
    // Invalidate first. Kill or extraction failure must never publish
    // a partial tree. Extract inside a child chroot as on the inline path.
    dir.deleteFile(io, "ready") catch |err| if (err != error.FileNotFound) return err;
    try dir.deleteTree(io, "tree");
    try dir.createDir(io, "tree", .default_dir);
    const pid = linux.syscall5(.clone, @backingInt(linux.SIG.CHLD), 0, 0, 0, 0);
    if (pid > std.math.maxInt(i32)) return error.CloneFailed;
    if (pid == 0) {
        populate(io, base_index, settings, setup) catch |err| {
            std.debug.print("{s}\n", .{@errorName(err)});
            std.process.exit(126);
        };
        std.process.exit(0);
    }
    var status: i32 = 0;
    if (linux.wait4(@intCast(pid), &status, 0, null) != pid) return error.WaitFailed;
    // The extractor already wrote its diagnostic. Foreground control v1
    // permits only one line per stream.
    if (status == 126 << 8) std.process.exit(126);
    if (status != 0) return error.ExtractFailed;
    try dir.writeFile(io, .{ .sub_path = "ready", .data = manifest });
}

// Linux v6.12.121 asm-generic/statfs.h. Charge the extracted base
// against the original per-slot tmpfs budget. Zero would mean unlimited.
fn mountWritable(lower: ?[:0]const u8) !void {
    var options: [96]u8 = undefined;
    var data: [:0]const u8 = rootOptions("0755");
    if (lower) |path| {
        const Stats = @import("guest_abi").struct_statfs;
        comptime {
            std.debug.assert(@sizeOf(Stats) == 120);
            std.debug.assert(@offsetOf(Stats, "f_bfree") == 24);
        }
        var stats: Stats = undefined;
        if (linux.syscall2(.statfs, @intFromPtr(path.ptr), @intFromPtr(&stats)) != 0)
            return error.BaseUsage;
        if (stats.f_bfree <= 0 or stats.f_ffree <= 0) return error.RootFull;
        data = try std.fmt.bufPrintSentinel(&options, "nr_blocks={d},nr_inodes={d},mode=0755", .{ stats.f_bfree, stats.f_ffree }, 0);
    }
    if (linux.mount("tmpfs", "/mnt", "tmpfs", flags_root, @intFromPtr(data.ptr)) != 0) return error.MountFailed;
}

const upper_paths = slots.paths("/bases/rw", true, "");

// Reap after the last detached mount closes. A failed cleanup is retried
// before admitting a new generation in this slot.
pub fn discardUpper(index: u16) void {
    if (!disk_roots) return;
    const io = Io.Threaded.global_single_threaded.io();
    Io.Dir.cwd().deleteTree(io, upper_paths[index]) catch |err| {
        std.log.warn("root cleanup slot={d}: {s}", .{ index, @errorName(err) });
    };
}

// A retained overlay bypasses this path. Only recycle the slot after the
// supervisor has dropped its last root descriptor and reaped its processes.
fn mountUpper(io: Io, index: u16, lower: [:0]const u8) !void {
    if (!disk_roots) return mountWritable(lower);
    const path = upper_paths[index];
    try Io.Dir.cwd().deleteTree(io, path);
    if (linux.mkdirat(linux.AT.FDCWD, path.ptr, 0o700) != 0) return error.UpperDirectory;
    if (linux.mount(path.ptr, "/mnt", null, linux.MS.BIND, 0) != 0) return error.UpperMount;
}

fn mountRoot(io: Io, index: u16, settings: launch.Settings, file: ?Io.File, offset: *u64, setup: ?i32) !void {
    if (settings.base) |base| {
        if (base.index >= base_count) return error.InvalidBase;
        if (base.manifest.len != 64 or base.diff_ids.len != settings.layers) return error.InvalidBase;
        if (base.overlay) {
            try ensureBase(io, base.index, settings, setup);
            try mountUpper(io, index, bases[base.index]);
            const tmp = try Io.Dir.openDirAbsolute(io, "/mnt", .{});
            defer tmp.close(io);
            for ([_]Str{ "upper", "work", "merged" }) |name| try tmp.createDir(io, name, .default_dir);
            const options = overlays[base.index];
            if (linux.mount("overlay", "/mnt/merged", "overlay", flags_root, @intFromPtr(options.ptr)) != 0)
                return error.OverlayMount;
            return enter("/mnt/merged");
        }
        try mountWritable(null);
        const layers = try archive(io, base.index);
        defer layers.close(io);
        try enter("/mnt");
        var start: u64 = 0;
        return extract(io, layers, &start, settings, setup);
    }
    try mountWritable(null);
    try enter("/mnt");
    try extract(io, file orelse return error.InvalidBase, offset, settings, null);
}

// Linux 6.12.121 include/uapi/linux/mount.h and fs/namespace.c.
// Clone only the root mount. Keep its backing files alive through reap,
// leaving /proc, /dev, private tmpfs and volumes to the next launch.
// Linux 6.12.121 kernel/nsproxy.c setns(pidfd) and kernel/fork.c.
// open_tree requires a mount in the caller's namespace. A trusted helper
// shares only the fd table and launch mapping, never PID 1's fs context.
// PID 1 waits before using the descriptor or destroying the mapping.
pub fn retainRoot(target: i32, saved: *LaunchRecord) !i32 {
    if (!saved.prepared) return error.NotReady;
    return cloneRoot(target, saved);
}

pub fn cloneRoot(target: i32, saved: *LaunchRecord) !i32 {
    const flags = linux.CLONE.FILES | @as(u32, @backingInt(linux.SIG.CHLD));
    const pid = linux.syscall5(.clone, flags, 0, 0, 0, 0);
    if (pid > std.math.maxInt(i32)) return error.CloneFailed;
    if (pid == 0) {
        if (linux.setns(target, linux.CLONE.NEWNS) != 0) std.process.exit(1);
        const path: [*:0]const u8 = if (saved.merged) "/mnt/merged" else "/mnt";
        const open_tree_clone = 1;
        const cloexec: u32 = @bitCast(linux.O{ .CLOEXEC = true });
        const raw = linux.syscall3(.open_tree, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path), open_tree_clone | cloexec);
        if (raw > std.math.maxInt(i32)) std.process.exit(2);
        saved.retained = @intCast(raw);
        std.process.exit(0);
    }
    var status: i32 = 0;
    if (linux.wait4(@intCast(pid), &status, 0, null) != pid) std.process.exit(53);
    if (status != 0) return error.CloneRoot;
    return saved.retained;
}

fn restoreRoot(fd: i32, read_only: bool) !void {
    const move_mount_f_empty_path = 4;
    if (linux.syscall5(.move_mount, @intCast(fd), @intFromPtr(""), @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr("/mnt"), move_mount_f_empty_path) != 0) return error.RestoreRoot;
    // Setup writes resolv.conf before restoring the original read-only
    // policy below. This detached clone is private to the trusted child.
    if (read_only and linux.mount(null, "/mnt", null, flags_root | linux.MS.BIND | linux.MS.REMOUNT, 0) != 0)
        return error.RestoreRoot;
    try enter("/mnt");
}

// Linux v6.12 mmap(2), MAP_SHARED | MAP_ANONYMOUS. The launch child
// copies its bounded record before execve closes the readiness channel.
// Only the supervisor and trusted fork children retain the mapping.
pub const LaunchRecord = struct {
    retain_root: bool,
    host_pid: bool,
    host_network: bool,
    // The supervisor owns this duplicate across retained-root restarts.
    pid_owner: ?i32,
    monitored: bool,
    policy: @import("../container/restart.zig"),
    ids: identity.Ids,
    accounts: identity.Accounts,
    bindings: @import("../network/publish.zig").Set,
    membership: u8,
    endpoint: ?@import("../network/ipam.zig").Endpoint = null,
    vip_port: u16,
    timing: ?@import("../container/health.zig").Timing,
    root_fd: i32,
    retained: i32,
    merged: bool,
    prepared: bool,
    inline_settings: bool,
    extraction: bool,
    // One probe launcher writes this shared flag. The supervisor only
    // reads it after wait4 and resets it before the next fork.
    probe_timeout: bool,
    len: usize,
    bytes: [launch.settings_max]u8,
    secrets: runtime.Packet,

    pub fn create() !*LaunchRecord {
        const raw = linux.mmap(null, @sizeOf(LaunchRecord), .{ .READ = true, .WRITE = true }, .{
            .TYPE = .SHARED,
            .ANONYMOUS = true,
        }, -1, 0);
        if (linux.errno(raw) != .SUCCESS or raw == 0) return error.LaunchMapping;
        const mapping: *LaunchRecord = @ptrFromInt(raw);
        mapping.retain_root = false;
        mapping.inline_settings = false;
        mapping.pid_owner = null;
        mapping.host_pid = false;
        mapping.host_network = false;
        return mapping;
    }

    pub fn sharesPid(self: *const LaunchRecord) bool {
        return self.host_pid or self.pid_owner != null;
    }

    pub fn destroy(self: *LaunchRecord) void {
        if (self.pid_owner) |fd| {
            if (fd >= 0 and linux.close(fd) != 0) std.process.exit(53);
        }
        if (linux.munmap(@ptrCast(self), @sizeOf(LaunchRecord)) != 0) std.process.exit(53);
    }
};

// Moby v28.5.1 daemon/oci_linux.go and Linux 6.12.121
// Documentation/networking/ip-sysctl.rst, ip_unprivileged_port_start.
// Only IMG creates a fresh netns. Temporarily mount proc on the trusted
// staging mountpoint before entering the image. The image still gets
// filtered read-only procfs and an empty capability set.
fn privatePorts() !void {
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    if (linux.mount("proc", "/mnt", "proc", flags, 0) != 0) return error.NetworkProcMount;
    const path = "/mnt/sys/net/ipv4/ip_unprivileged_port_start";
    const raw = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    if (raw > std.math.maxInt(i32)) return error.PortRangeOpen;
    const fd: i32 = @intCast(raw);
    const n = linux.write(fd, "0", 1);
    if (linux.close(fd) != 0 or n != 1) return error.PortRangeWrite;
    if (linux.umount2("/mnt", 0) != 0) return error.NetworkProcUnmount;
}

fn replaceFile(io: Io, dir: Io.Dir, path: Str, bytes: Str) !void {
    // Never follow an image link or modify its hard-link peers on restart.
    dir.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn networkFiles(io: Io, root: Io.Dir, settings: launch.Settings, nat: bool, index: u16) !void {
    const private = settings.service_name.len != 0;
    const name = settings.hostname;
    const resolver = settings.dns.configured() or nat or settings.egress or private;
    if (!resolver and settings.extra_hosts.len == 0 and name.len == 0) return;
    root.createDir(io, "etc", .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };
    const etc = try root.openDir(io, "etc", .{ .follow_symlinks = false });
    defer etc.close(io);
    if (resolver) {
        const dns = @import("../network/dns_config.zig");
        const mode: dns.Mode = if (private) .private else if (nat or settings.egress) .default else .isolated;
        var buffer: [dns.file_bytes_max]u8 = undefined;
        try replaceFile(io, etc, "resolv.conf", try dns.render(settings.dns, mode, &buffer));
    }
    if (name.len == 0 and settings.extra_hosts.len == 0) return;
    const hosts = @import("../network/extra_hosts.zig");
    const link = @import("../network/link.zig");
    const ip = if (nat) link.guest else if (settings.endpoint) |ep| @import("../network/ipam.zig").bytes(ep.ip) else if (private) @import("../network/discovery.zig").endpoint(index, @ctz(settings.membership)) else if (settings.egress)
        @import("../network/bridge.zig").address(index, !private)
    else
        link.local;
    var buffer: hosts.File = @splat(0);
    const gateway = if (settings.endpoint) |ep| @import("../network/ipam.zig").bytes(ep.pool.gateway) else null;
    try replaceFile(io, etc, "hosts", try hosts.renderFile(settings.extra_hosts, private, name, ip, gateway, &buffer));
    if (name.len != 0) {
        // Linux 6.12.121 kernel/sys.c sethostname, in the new UTS namespace.
        if (linux.syscall2(.sethostname, @intFromPtr(name.ptr), name.len) != 0) return error.SetHostname;
        try replaceFile(io, etc, "hostname", try std.fmt.bufPrint(&buffer, "{s}\n", .{name}));
    }
}

// IMG owns a fresh CLONE_NEWNET namespace. Only connected or named
// services need a veth. Others still need loopback for local IPC.
fn configureNetwork(settings: launch.Settings, setup: ?i32, slot_index: u16) !void {
    if (settings.membership == 0) return error.InvalidNetwork;
    const bridge = @import("../network/bridge.zig");
    if (settings.service_name.len == 0 and !settings.egress)
        return @import("../network/network.zig").configure(.LOC);
    const name = if (settings.service_name.len == 0) bridge.standalone else settings.service_name;
    try bridge.join(setup orelse return error.NoBridge, name, settings.container_alias, slot_index, settings.membership);
    if (settings.endpoint) |ep| {
        try ep.pool.validate();
        try ep.pool.check(ep.ip);
        const addr = @import("../network/ipam.zig").bytes;
        try @import("../network/network.zig").configureSubnet("svc0:ipam", addr(ep.ip), addr(ep.pool.mask()));
    }
    try @import("../network/network.zig").outbound(settings.service_name.len == 0, settings.membership, settings.egress, settings.endpoint, slot_index);
}

fn volumeInitUid(settings: *const launch.Settings, uid: u32) ?u32 {
    return if (settings.image_init or settings.user.len != 0) uid else null;
}

fn prepareIdentity(io: Io, root: Io.Dir, saved: ?*LaunchRecord, settings: *const launch.Settings) !identity.Ids {
    if (settings.cap_add != 0 and (saved == null or saved.?.sharesPid())) return error.InvalidCapabilities;
    if (settings.image_init) {
        if (saved == null or saved.?.sharesPid() or settings.user.len != 0 or saved.?.secrets.len != 0)
            return error.RootIdentity;
        if (@import("../container/mount.zig").initStorage(settings.mounts) == .denied) return error.RootIdentity;
    }
    const ids = if (saved) |slot| blk: {
        if (slot.root_fd >= 0) return slot.ids;
        slot.accounts.capture(io, root);
        slot.ids = if (settings.image_init) .{ .uid = 0, .gid = 0 } else try slot.accounts.service(settings.user, slot.sharesPid());
        break :blk slot.ids;
    } else try identity.resolve(io, root, settings.user);
    if (!settings.image_init and settings.user.len == 0 and !settings.read_only_root)
        try workdir.prepare(io, root, settings.cwd, ids, settings.image_workdir);
    return ids;
}

fn prepareImage(io: Io, settings: *const launch.Settings, saved: ?*LaunchRecord, setup: ?i32) !void {
    if (settings.layers > 32) return error.TooManyLayers;
    if (!settings.prepare_only) return;
    const base = settings.base orelse return error.InvalidBase;
    if (!base.overlay or base.index >= base_count or base.manifest.len != 64 or base.diff_ids.len != settings.layers) return error.InvalidBase;
    try ensureBase(io, base.index, settings.*, Meter.socket(saved, setup));
    std.process.exit(0);
}

fn validateHost(nat: bool, saved: ?*LaunchRecord, settings: launch.Settings) !void {
    if (!nat) return privatePorts();
    if (saved != null and saved.?.host_network) {
        if (settings.cap_add & (1 << linux.CAP.NET_ADMIN) != 0 or settings.service_name.len != 0 or
            settings.endpoint != null or settings.bindings.len != 0) return error.InvalidNetwork;
    }
}

fn socketRequest(entry: @import("../container/mount.zig").Named) [1]u8 {
    return .{if (entry.control()) 'D' else '?'};
}

const NamedMount = @import("../container/mount.zig").Named;

const TargetPolicy = struct { create: bool, init_uid: ?u32 };

fn targetPolicy(previous: []const NamedMount, volume: NamedMount, uid: ?u32) TargetPolicy {
    // Longest matching parent controls access. Only create directory
    // mountpoints for volumes beneath an explicitly writable bind.
    var i = previous.len;
    while (i > 0) {
        i -= 1;
        const outer = previous[i];
        const suffix = std.mem.cutPrefix(u8, volume.target, outer.target) orelse continue;
        if (!std.mem.startsWith(u8, suffix, "/")) continue;
        return .{
            .create = volume.source == .volume and !outer.read_only and
                (outer.source == .live or outer.source.localBind()),
            .init_uid = null,
        };
    }
    return .{ .create = true, .init_uid = uid };
}

fn prepareVolumes(io: Io, root: Io.Dir, selected: *@import("../volumes/volume_guest.zig").Trees, fresh: bool) !void {
    for (selected.list.slice(), 0..) |entry, i| {
        if (entry.source != .volume) continue;
        if (fresh and !entry.no_copy) try seedVolume(io, root, entry.target[1..], selected.fds[i]);
        try selected.finishVolume(i, entry.read_only);
    }
}

fn seedVolume(io: Io, root: Io.Dir, target: Str, fd: i32) !void {
    const parent_dir = walkParent(io, root, target, false) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer parent_dir.close(io);
    const src = parent_dir.openDir(io, std.fs.path.basename(target), .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer src.close(io);
    try @import("../volumes/populate.zig").seed(io, fd, src);
}

const LaunchInput = struct {
    file: ?Io.File,
    data: Str,

    fn load(io: Io, index: u16, saved: ?*LaunchRecord, prefix: *launch.LaunchPrefix) !LaunchInput {
        // PID 1 copied the bounded packet before fork. Retained roots
        // reuse that private copy across restarts, just as exec does.
        if (saved) |slot| {
            if (slot.inline_settings) {
                if (slot.len == 0 or slot.len > slot.bytes.len) return error.InvalidLength;
                return .{ .file = null, .data = slot.bytes[0..slot.len] };
            }
        }
        const file = try Io.Dir.cwd().openFile(io, launches[index], .{ .follow_symlinks = false });
        errdefer file.close(io);
        const data = try readSettings(io, file, prefix);
        if (saved) |slot| {
            @memcpy(slot.bytes[0..data.len], data);
            slot.len = data.len;
        }
        return .{ .file = file, .data = data };
    }

    fn parse(input: LaunchInput, a: std.mem.Allocator, saved: ?*LaunchRecord) !launch.Settings {
        const settings = try std.json.parseFromSliceLeaky(launch.Settings, a, input.data, .{});
        if (input.file == null and settings.base == null) return error.InvalidBase;
        if (saved) |slot| {
            slot.bindings = .{};
            for (settings.bindings) |binding| try slot.bindings.append(binding);
            slot.membership = settings.membership;
            slot.endpoint = settings.endpoint;
            slot.vip_port = settings.vip_port;
        }
        return settings;
    }
};

// Inspect the image tree and the private upper before any container mounts.
pub fn inspectSize(
    io: Io,
    index: u16,
    saved: ?*LaunchRecord,
) !@import("../container/inspect_size.zig").Sizes {
    if (!disk_roots) return error.UnsupportedRoot;
    // SAFETY: LaunchInput.load returns only initialized bytes.
    var prefix: launch.LaunchPrefix = undefined;
    const input: LaunchInput = if (saved) |record| blk: {
        if (record.len == 0 or record.len > record.bytes.len) return error.InvalidLength;
        break :blk .{ .file = null, .data = record.bytes[0..record.len] };
    } else try LaunchInput.load(io, index, null, &prefix);
    defer if (input.file) |file| file.close(io);
    var scratch: [131072]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const settings = try input.parse(fixed.allocator(), null);
    const base = settings.base orelse return error.InvalidBase;
    if (!base.overlay or base.index >= base_count or base.manifest.len != 64 or
        base.diff_ids.len != settings.layers or settings.layers > 32) return error.InvalidBase;
    if (saved == null) try ensureBase(io, base.index, settings, null);
    const measure = @import("inspect_size.zig").measure;
    const image_size = try measure(io, trees[base.index]);
    const writable = if (saved != null) blk: {
        var path: [64]u8 = undefined;
        const upper = try std.fmt.bufPrint(&path, "{s}/upper", .{upper_paths[index]});
        break :blk try measure(io, upper);
    } else 0;
    return .{ .writable = writable, .root = try std.math.add(u48, image_size, writable) };
}

pub fn run(io: Io, nat: bool, slot_index: u16, setup: ?i32, saved: ?*LaunchRecord) !noreturn {
    // SAFETY: load returns only initialized bytes from the file or the packet.
    var prefix: launch.LaunchPrefix = undefined;
    const input = try LaunchInput.load(io, slot_index, saved, &prefix);
    var offset: u64 = launch.settings_offset + input.data.len;
    var scratch: [131072]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fixed.allocator();
    var settings = try input.parse(a, saved);
    try prepareImage(io, &settings, saved, setup);
    try validateHost(nat, saved, settings);

    const group = try @import("cgroup.zig").prepare(settings.limits, slot_index, setup, saved != null);
    // Pin every source before entering the image. Keep descriptors owned
    // here through partial setup, then release them before execve.
    const volumes = @import("../volumes/volume_guest.zig");
    var mount_trees = volumes.Trees{};
    defer mount_trees.close();
    for (settings.mounts) |entry| {
        if (entry.source != .guest or !entry.file) continue;
        const fd = setup orelse return error.MonitorNeedsPool;
        var reply: [1]u8 = undefined;
        const request = socketRequest(entry);
        if (linux.sendto(fd, &request, 1, linux.MSG.NOSIGNAL, null, 0) != 1 or
            linux.read(fd, &reply, 1) != 1 or reply[0] != '+') return error.MonitorSetup;
    }
    try mount_trees.prepareAll(io, settings.mounts, slot_index);
    if (saved != null and saved.?.root_fd >= 0) {
        try restoreRoot(saved.?.root_fd, settings.read_only_root);
    } else {
        const progress = Meter.socket(saved, setup);
        try mountRoot(io, slot_index, settings, input.file, &offset, progress);
    }
    const root = Io.Dir.cwd();
    if (input.file) |f| f.close(io);
    const ids = try prepareIdentity(io, root, saved, &settings);
    try prepareVolumes(io, root, &mount_trees, saved == null or saved.?.root_fd < 0);
    try devices(io, root);
    try processes(io, root);
    if (!nat) try configureNetwork(settings, setup, slot_index);
    try networkFiles(io, root, settings, nat, slot_index);
    var secret_env: [64]Str = undefined;
    if (saved) |slot| {
        if (slot.secrets.len != 0) {
            var entries: [runtime.limit]runtime.Entry = undefined;
            const grants = try slot.secrets.parse(&entries);
            try installSecrets(io, root, grants, settings);
            settings.env = try secretEnvironment(a, &secret_env, settings.env, grants);
        }
    }
    for (mount_trees.list.slice(), 0..) |volume, i| {
        const policy = targetPolicy(mount_trees.list.slice()[0..i], volume, volumeInitUid(&settings, ids.uid));
        // Many images make /var/run a link to /run. Recognize only
        // those exact spellings and walk the new parent without links.
        var target = volume.target[1..];
        if (volume.source == .guest and volume.file) {
            const parent_dir = try walkParent(io, root, "var/run", true);
            defer parent_dir.close(io);
            var buf: [16]u8 = undefined;
            const n = linux.readlinkat(parent_dir.handle, "run", &buf, buf.len);
            if (n <= buf.len) {
                if (!std.mem.eql(u8, buf[0..n], "/run") and !std.mem.eql(u8, buf[0..n], "../run"))
                    return error.InvalidVolumeTarget;
                target = "run/docker.sock";
            }
        }
        const dir = try walkParent(io, root, target, policy.create);
        defer dir.close(io);
        try volumes.attach(io, mount_trees.fds[i], dir, volume, policy.create, policy.init_uid);
    }
    mount_trees.close();
    if (settings.private_tmp) {
        // Linux 6.12.121 Documentation/filesystems/tmpfs.rst. Reject an
        // image symlink before mounting in the still-private namespace.
        root.createDir(io, "tmp", .default_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        const tmp = try root.openDir(io, "tmp", .{ .follow_symlinks = false, .iterate = true });
        tmp.close(io);
        const flags = flags_root | linux.MS.NOEXEC;
        const data_tmp = "size=16m,nr_inodes=4096,mode=1777";
        if (linux.mount("tmpfs", "/tmp", "tmpfs", flags, @intFromPtr(data_tmp)) != 0)
            return error.TmpMount;
    }
    // Linux 6.12.121 fs/namespace.c do_reconfigure_mnt. Change only this
    // private root mount after setup. Child mounts keep their own flags.
    if (settings.read_only_root) {
        const flags = flags_root | linux.MS.BIND | linux.MS.REMOUNT | linux.MS.RDONLY;
        if (linux.mount(null, "/", null, flags, 0) != 0) return error.ReadOnlyRoot;
    }
    if (group) |fd| try @import("cgroup.zig").join(fd);
    if (saved) |slot| {
        slot.merged = slot.root_fd < 0 and settings.base != null and settings.base.?.overlay;
        slot.policy = settings.policy;
        slot.retain_root = settings.retain_root;
        if (slot.retain_root or settings.policy.mode != .no) {
            // Wick pool setup v1. Wait until PID 1 pins the writable root.
            // Even an immediate exit after exec must leave a restartable tree.
            const fd = setup orelse return error.RestartNeedsPool;
            var reply: [1]u8 = undefined;
            if (linux.sendto(fd, "!", 1, linux.MSG.NOSIGNAL, null, 0) != 1 or
                linux.read(fd, &reply, 1) != 1 or reply[0] != '+') return error.RestartRoot;
        }
    }
    return execute(a, settings, ids, saved, .inherit);
}

test "reject traversal and whiteouts targeting parent directories" {
    for ([_]Str{ "", "..", "/abs", "bin/../x", "a//b", "a/./b", "bin\x00x" }) |name| {
        try std.testing.expectError(error.BadPath, safe(name));
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.BadPath, remove(std.testing.io, tmp.dir, "foo/.wh..."));
    try std.testing.expectError(error.BadPath, remove(std.testing.io, tmp.dir, "foo/.wh."));
}

// Read only the original image settings. The exec child shares the live
// tmpfs mount and must never extract layers or change its parent's root.
pub fn execExisting(
    io: Io,
    run_id: u8,
    serial: u8,
    inline_exec: ?*const @import("../transport/protocol.zig").InlineExec,
    saved: *const LaunchRecord,
    slot: u16,
) !noreturn {
    const protocol = @import("../transport/protocol.zig");
    if (saved.len == 0 or saved.len > saved.bytes.len) return error.InvalidLength;
    const data = saved.bytes[0..saved.len];
    var buf: [protocol.exec_max + 1]u8 = undefined;
    const body = if (inline_exec != null and inline_exec.?.len == 0) blk: {
        const dir = try Io.Dir.cwd().openDir(io, "/image/src", .{});
        defer dir.close(io);
        const path = protocol.execPath(run_id, serial, slot);
        break :blk try dir.readFile(io, &path, &buf);
    } else "";
    if (body.len > protocol.exec_max) return error.ExecTooLarge;
    var scratch: [196608]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fixed.allocator();
    var args: protocol.InlineExec.Args = undefined;
    var settings = try std.json.parseFromSliceLeaky(launch.Settings, a, data, .{});
    var shell: [3]Str = undefined;
    const config: protocol.ExecConfig = if (inline_exec == null) blk: {
        const probe = try @import("../container/health.zig").Config.resolve(null, settings.probe) orelse
            return error.MissingHealthcheck;
        const test_args = probe.Test.?;
        shell = .{ "/bin/sh", "-c", test_args[1] };
        break :blk .{
            .Cmd = if (std.mem.eql(u8, test_args[0], "CMD")) test_args[1..] else &shell,
            .AttachStdout = true,
            .AttachStderr = true,
        };
    } else if (inline_exec.?.len != 0) inline_exec.?.unpack(&args) else try std.json.parseFromSliceLeaky(
        protocol.ExecConfig,
        a,
        body,
        .{ .ignore_unknown_fields = true },
    );
    try config.validate();
    if (inline_exec) |request| {
        if (config.Tty != request.tty or config.AttachStdin != request.stdin) return error.InvalidExecStream;
    }
    // Extend only this launch using the existing capability and namespace policy.
    if (config.Privileged) {
        if (saved.sharesPid() or saved.host_network) return error.InvalidCapabilities;
        settings.cap_add = @import("../container/capabilities.zig").supported;
    }
    for (settings.mounts) |volume| {
        if (volume.source == .disk) try @import("../workspace/disk_guest.zig").refresh(io);
        if (volume.source == .replica) try @import("../workspace/replica_guest.zig").refresh(io);
    }
    settings.argv = config.Cmd;
    if (config.WorkingDir.len > 0) settings.cwd = config.WorkingDir;
    var env: [64]Str = undefined;
    var secret_env: [64]Str = undefined;
    if (saved.secrets.len != 0) {
        var entries: [runtime.limit]runtime.Entry = undefined;
        settings.env = try secretEnvironment(a, &secret_env, settings.env, try saved.secrets.parse(&entries));
    }
    settings.env = try mergeEnv(&env, settings.env, config.Env orelse &.{});
    if (config.Tty and settings.env.len < env.len) {
        // An explicit TERM removal takes precedence over the TTY default.
        for (config.Env orelse &.{}) |pair| {
            if (std.mem.eql(u8, pair, "TERM")) break;
        } else {
            for (settings.env) |pair| {
                if (std.mem.startsWith(u8, pair, "TERM=")) break;
            } else {
                env[settings.env.len] = "TERM=xterm";
                settings.env = env[0 .. settings.env.len + 1];
            }
        }
    }
    try enter(if (saved.merged) "/mnt/merged" else "/mnt");
    const ids = if (config.User.len == 0)
        saved.ids
    else
        try saved.accounts.exec(config.User, saved.sharesPid());
    const mode: @import("isolation.zig").IdentityMode = if (config.User.len == 0)
        .inherit
    else if (config.Privileged)
        .privileged_override
    else
        .override;
    return execute(a, settings, ids, null, mode);
}

const mergeEnv = @import("../container/launch.zig").mergeEnv;

test "exec environment overrides exact keys and rejects excess variables" {
    var env: [64]Str = undefined;
    const merged = try mergeEnv(&env, &.{ "AB=keep", "A=old" }, &.{ "A=a=b", "NEW=yes" });
    try std.testing.expectEqual(3, merged.len);
    try std.testing.expectEqualStrings("AB=keep", merged[0]);
    try std.testing.expectEqualStrings("A=a=b", merged[1]);
    try std.testing.expectEqualStrings("NEW=yes", merged[2]);
    const full: [64]Str = @splat("A=old");
    try std.testing.expectError(error.InvalidEnvironment, mergeEnv(&env, &full, &.{"B=2"}));
}

test "hard links require an existing regular file within the extraction root" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(t.io, .{ .sub_path = "file", .data = "abc" });
    try dir.symLink(t.io, "file", "link", .{});
    var header: [512]u8 = @splat(0);
    header[156] = '1';
    @memcpy(header[0..5], "alias");
    @memcpy(header[157..161], "file");
    try hardLink(t.io, dir, &header, null, true);
    try t.expectError(error.FileNotFound, dir.statFile(t.io, "alias", .{}));
    try hardLink(t.io, dir, &header, null, false);
    const src = try dir.statFile(t.io, "file", .{});
    const dst = try dir.statFile(t.io, "alias", .{});
    try t.expectEqual(src.inode, dst.inode);
    @memcpy(header[157..161], "link");
    try t.expectError(error.BadLink, hardLink(t.io, dir, &header, null, false));
    @memcpy(header[157..161], "../x");
    try t.expectError(error.BadPath, hardLink(t.io, dir, &header, null, false));
    @memcpy(header[157..161], "file");
    header[124] = '1';
    try t.expectError(error.BadLink, hardLink(t.io, dir, &header, null, false));
    header[156] = '3';
    try t.expectError(error.TarUnsupportedHeader, hardLink(t.io, dir, &header, null, false));
}

test "sibling walks drop the cached parent before replacing an ancestor" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var cached: Parent = .{};
    defer cached.close(t.io);
    const first = try cached.get(t.io, tmp.dir, "a/b/first");
    const second = try cached.get(t.io, tmp.dir, "a/b/second");
    try t.expectEqual(first.handle, second.handle);
    const root = try cached.get(t.io, tmp.dir, "a");
    try root.deleteTree(t.io, "a");
    try root.symLink(t.io, ".", "a", .{});
    if (cached.get(t.io, tmp.dir, "a/b/third")) |_| return error.FollowedSymlink else |err| switch (err) {
        error.SymLinkLoop, error.NotDir => {},
        else => return err,
    }
    try t.expect(cached.dir == null);
}

fn secretEnvironment(a: std.mem.Allocator, env: *[64]Str, base: []const Str, grants: []const runtime.Entry) ![]const Str {
    var overrides: [runtime.limit]Str = undefined;
    var n: usize = 0;
    for (grants) |entry| {
        if (!entry.env) continue;
        overrides[n] = try std.fmt.allocPrint(a, "{s}={s}", .{ entry.target, entry.value });
        n += 1;
    }
    return mergeEnv(env, base, overrides[0..n]);
}

// Linux v6.8 mount(2), tmpfs(5). The container has no processes yet.
// Walk without following image links before mounting inside the private root.
fn installSecrets(io: Io, root: Io.Dir, grants: []const runtime.Entry, settings: launch.Settings) !void {
    for (grants) |entry| {
        if (!entry.env) break;
    } else return;
    for (settings.mounts) |v| if (runtime.conflicts(v.target)) return error.SecretMountConflict;
    const mountpoint = try parent(io, root, "run/secrets/.");
    mountpoint.close(io);
    const flags = linux.MS.NODEV | linux.MS.NOSUID | linux.MS.NOEXEC;
    const path = "/run/secrets";
    if (linux.mount("tmpfs", path, "tmpfs", flags, @intFromPtr("size=128k,nr_inodes=32,mode=0755")) != 0) return error.SecretMount;
    const dir = try root.openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    for (grants) |entry| {
        if (entry.env) continue;
        const file = try dir.createFile(io, entry.target, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, entry.value);
        if (linux.fchown(file.handle, entry.uid, entry.gid) != 0 or linux.fchmod(file.handle, entry.mode) != 0)
            return error.SecretPermissions;
    }
    if (linux.mount(null, path, null, flags | linux.MS.RDONLY | linux.MS.REMOUNT, 0) != 0) return error.SecretReadOnly;
}

test "layer reader hashes skipped bytes without crossing into the next record" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "archive", .{ .read = true });
    defer file.close(t.io);
    const payload = try t.allocator.alloc(u8, 200_000);
    defer t.allocator.free(payload);
    @memset(payload, 42);
    try file.writePositionalAll(t.io, payload, 4);
    try file.writePositionalAll(t.io, "next", payload.len + 4);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(payload);
    const digest = "sha256:".* ++ std.fmt.bytesToHex(hash.finalResult(), .lower);
    var buf: [512]u8 = undefined;
    var layer = Layer{
        .io = t.io,
        .file = file,
        .offset = 4,
        .left = payload.len,
        .reader = .{ .vtable = &.{ .stream = Layer.stream }, .buffer = &buf, .seek = 0, .end = 0 },
    };
    var truncated = layer;
    var corrupt = layer;
    truncated.left += 5;
    try t.expectEqual(42, try layer.reader.takeByte());
    try t.expectEqual(payload.len - 1, layer.remaining());
    try layer.verify(&digest);
    try t.expectEqual(payload.len + 4, layer.offset);
    try t.expectError(error.ReadFailed, truncated.verify(&digest));
    try file.writePositionalAll(t.io, "!", 1024);
    try t.expectError(error.DiffMismatch, corrupt.verify(&digest));
}

test "launch prefix rejects truncated and oversized settings and excludes layer bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "prefix", .{ .read = true });
    defer file.close(t.io);
    var buf: launch.LaunchPrefix = @splat(0);
    try file.writePositionalAll(t.io, launch.magic, 0);
    try t.expectError(error.ShortRecord, readSettings(t.io, file, &buf));
    var length: launch.Length = @splat(0);
    for ([_]u64{ 0, launch.settings_max + 1, std.math.maxInt(u64) }) |size| {
        std.mem.writeInt(u64, &length, size, .little);
        try file.writePositionalAll(t.io, &length, launch.magic.len);
        try t.expectError(error.InvalidLength, readSettings(t.io, file, &buf));
    }
    std.mem.writeInt(u64, &length, 2, .little);
    try file.writePositionalAll(t.io, &length, launch.magic.len);
    try file.writePositionalAll(t.io, "{", launch.settings_offset);
    try t.expectError(error.ShortRecord, readSettings(t.io, file, &buf));
    try file.writePositionalAll(t.io, "{}layer", launch.settings_offset);
    try t.expectEqualStrings("{}", try readSettings(t.io, file, &buf));
    try file.writePositionalAll(t.io, "!", 0);
    try t.expectError(error.InvalidMagic, readSettings(t.io, file, &buf));
}

test "guest validates v2 record sizes before advancing the cursor" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "record", .{ .read = true });
    defer file.close(t.io);
    var offset: u64 = 0;
    try file.writePositionalAll(t.io, &.{ 0, 2, 0, 0 }, 0);
    try t.expectError(error.ShortRecord, recordSize(t.io, file, &offset, 8 << 30));
    try file.writePositionalAll(t.io, &.{ 1, 0, 0, 0 }, 4);
    try t.expectError(error.InvalidLength, recordSize(t.io, file, &offset, 4 << 30));
    try t.expectEqual(0, offset);
    try t.expectEqual(0x1_0000_0200, try recordSize(t.io, file, &offset, 8 << 30));
    try t.expectEqual(8, offset);
    try file.writePositionalAll(t.io, &@as([8]u8, @splat(255)), offset);
    try t.expectError(error.InvalidLength, recordSize(t.io, file, &offset, std.math.maxInt(usize)));
    try t.expectEqual(8, offset);
}

test "PAX hard links use the complete target and reject ambiguous records" {
    const t = std.testing;
    var prefix: [1024]u8 = @splat(0);
    prefix[156] = 'x';
    @memcpy(prefix[124..127], "163");
    const target: [101]u8 = @splat('a');
    @memcpy(prefix[512..][0..115], "115 linkpath=" ++ target ++ "\n");
    try t.expectEqualStrings(&target, (try paxTarget(&prefix)).?);
    prefix[513] = '0';
    try t.expectError(error.BadLink, paxTarget(&prefix));
    prefix[513] = '1';
    prefix[540] = '\n';
    try t.expectError(error.BadLink, paxTarget(&prefix));
}

test "PAX timestamps preserve the hard link header or explicit target" {
    const t = std.testing;
    const timestamp = "22 mtime=1793854365.0\n";
    const link = "17 linkpath=./ab\n";
    try t.expectEqual(null, try linkAttributes(timestamp));
    try t.expectEqualStrings("ab", (try linkAttributes(timestamp ++ link ++ timestamp)).?);
    try t.expectError(error.BadLink, linkAttributes(link ++ timestamp ++ link));
    try t.expectError(error.BadLink, linkAttributes(timestamp ++ "12 path=foo\n"));
    try t.expectError(error.BadLink, linkAttributes(timestamp ++ "99 mtime=0\n"));
}

test {
    _ = @import("inspect_size.zig");
}
