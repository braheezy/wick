// BuildKit v0.26.2 api/services/control/control.proto and session/grpchijack.
// One Unix socket carries Session, Solve and Status. Closing it cancels all
// RPCs before releasing any per-build files or credentials.
const std = @import("std");
const c = std.c;
const u = @import("../runtime/util.zig");
const Str = u.Str;
const A = u.A;
const p = @import("proto.zig");
const t = p.tags;
const H2 = @import("http2.zig");
const client = @import("../client.zig");
const Control = @This();
const RegistryRetry = @import("RegistryRetry.zig");
const Stream = struct { rpc: H2.Rpc = .{}, done: bool = false };
fd: i32,
h: H2 = .{},
streams: [3]Stream = @splat(.{}),
a: A,
registry: RegistryRetry = .{},
fn open(a: A, endpoint: Str) !Control {
    const path = std.mem.cutPrefix(u8, endpoint, "unix://") orelse return error.ExpectedBuildKitUnixSocket;
    const fd = try connect(path, 120);
    errdefer _ = c.close(fd);
    var ctl = Control{ .a = a, .fd = fd };
    errdefer ctl.h.deinit();
    try ctl.h.start(true);
    return ctl;
}
pub fn connect(path: Str, timeout_s: u32) !i32 {
    var addr = c.sockaddr.un{ .path = @splat(0) };
    if (std.mem.findScalar(u8, path, 0) != null or path.len >= addr.path.len or !std.fs.path.isAbsolute(path)) return error.InvalidBuildKitSocket;
    @memcpy(addr.path[0..path.len], path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    for ([_]u32{ c.SO.RCVTIMEO, c.SO.SNDTIMEO }) |option| {
        const timeout = c.timeval{ .sec = timeout_s, .usec = 0 };
        if (c.setsockopt(fd, c.SOL.SOCKET, option, &timeout, @sizeOf(@TypeOf(timeout))) != 0) return error.SocketFailed;
    }
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.BuildKitConnection;
    return fd;
}
fn close(ctl: *Control) void {
    _ = c.close(ctl.fd);
    for (&ctl.streams) |*s| s.rpc.deinit();
    ctl.h.deinit();
}
fn request(ctl: *Control, id: u32, path: Str, body: ?Str, extra: Str) !void {
    var e = H2.Hpack.Encode{ .a = ctl.a };
    try e.add(":method", "POST");
    try e.add(":scheme", "http");
    try e.add(":path", path);
    try e.add(":authority", "localhost");
    try e.add("content-type", "application/grpc");
    try e.add("te", "trailers");
    try e.bytes.appendSlice(ctl.a, extra);
    try ctl.h.frame(1, 4, id, e.bytes.items);
    const rpc = &ctl.streams[id / 2].rpc;
    rpc.* = .{ .id = id, .credit = ctl.h.initial, .end = body != null };
    if (body) |bytes| try rpc.send(bytes);
}
fn flush(ctl: *Control) !void {
    for (&ctl.streams) |*s| try s.rpc.flush(&ctl.h);
    if (ctl.h.output.items.len > 0) {
        try client.writeAll(ctl.fd, ctl.h.output.items);
        ctl.h.output.clearRetainingCapacity();
    }
}
fn read(ctl: *Control) !void {
    var buf: [32768]u8 = undefined;
    const n = c.read(ctl.fd, &buf, buf.len);
    if (n <= 0) return error.BuildKitDisconnected;
    try ctl.h.feed(buf[0..@intCast(n)]);
}
fn accept(ctl: *Control, raw: H2.Frame) !?*Stream {
    const f = try ctl.h.handle(raw, &ctl.streams) orelse return null;
    if (f.id > 5 or f.id % 2 == 0) return error.InvalidStream;
    const stream = &ctl.streams[f.id / 2];
    if (stream.rpc.id != f.id) return error.InvalidStream;
    if (f.kind == 3) {
        if (stream.done) return null;
        return error.StreamReset;
    }
    if (stream.done) return error.StreamClosed;
    if (f.kind == 0) {
        if (f.flags & 1 != 0) return error.MissingTrailers;
        try stream.rpc.receive(&ctl.h, f.data);
        return stream;
    }
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const h = try ctl.h.table.decode(scratch.allocator(), f.data);
    if (h.get(":status")) |status| if (!u.eq(u8, status, "200")) return error.BadBuildKitStatus;
    if (f.flags & 1 != 0) {
        const code = h.get("grpc-status") orelse return error.MissingStatus;
        if (!u.eq(u8, code, "0")) {
            if (f.id == 3 and (u.eq(u8, code, "2") or u.eq(u8, code, "13") or u.eq(u8, code, "14"))) {
                const message = h.get("grpc-message") orelse "";
                if (ctl.registry.transientStatus(message)) |status| {
                    ctl.registry.status = status;
                    return error.RegistryManifestUnavailable;
                }
            }
            try client.writeAll(2, try u.fmt(ctl.a, "BuildKit RPC {d} failed ({s}) {s}\n", .{ f.id, code, h.get("grpc-message") orelse "" }));
            return error.BuildKitRejected;
        }
        if (stream.rpc.rx.items.len != 0) return error.PartialMessage;
        stream.done = true;
    }
    return null;
}
pub fn inspect(a: A, endpoint: Str) !void {
    var ctl = try open(a, endpoint);
    defer ctl.close();
    try ctl.request(1, t.Control.ListWorkers, "", "");
    while (!ctl.streams[0].done) {
        try ctl.flush();
        try ctl.read();
        while (try ctl.h.next()) |raw| {
            defer ctl.h.finish(raw);
            const s = try ctl.accept(raw) orelse continue;
            while (try s.rpc.message()) |data| {
                defer H2.discard(&s.rpc.rx, data.len + 5);
                var rows = p.Decode{ .rest = data };
                while (try rows.next()) |row| {
                    if (row.tag != t.ListWorkersResponse.record) continue;
                    try u.line(a, try p.get(row.data, t.WorkerRecord.ID));
                    var fields = p.Decode{ .rest = row.data };
                    while (try fields.next()) |field| {
                        if (field.tag != t.WorkerRecord.platforms) continue;
                        try u.line(a, try u.fmt(a, "{s}/{s}", .{ try p.get(field.data, t.Platform.OS), try p.get(field.data, t.Platform.Architecture) }));
                    }
                }
            }
        }
    }
}

// The CLI runs one solve at a time. Only interrupt the transport in the
// signal handler. Normal error unwinding closes streams, unlocks the profile
// and removes temporary Dockerfiles, image archives and linked OCI layouts.
var active_socket = std.atomic.Value(i32).init(-1);
fn interrupt(_: std.posix.SIG) callconv(.c) void {
    const fd = active_socket.load(.acquire);
    if (fd >= 0) _ = c.shutdown(fd, c.SHUT.RDWR);
}
const Request = @import("request.zig");
const Session = @import("session.zig");
pub fn solve(req: *Request, endpoint: Str, builder: Str) !u.V {
    const retries = try RegistryRetry.limit(req.env.getPosix("WICK_BUILD_RETRIES"));
    for (0..@as(usize, retries) + 1) |attempt| {
        var status: u16 = 0;
        const result = solveOnce(req, endpoint, builder, &status) catch |err| {
            if (err != error.RegistryManifestUnavailable) return err;
            if (attempt == retries) {
                var final: [96]u8 = undefined;
                const reason = try std.fmt.bufPrint(&final, "Registry manifest HTTP {d} after {d} attempt(s)\n", .{ status, attempt + 1 });
                try @import("../progress/report.zig").diagnostic(2, reason);
                return err;
            }
            const delay = @as(u32, 1) << @intCast(attempt);
            if (!req.quiet) {
                var buf: [128]u8 = undefined;
                const message = try std.fmt.bufPrint(&buf, "Registry manifest HTTP {d}. Retrying build in {d}s ({d}/{d})\n", .{ status, delay, attempt + 1, retries });
                try @import("../progress/report.zig").diagnostic(2, message);
            }
            try std.Io.sleep(req.io, .fromSeconds(delay), .awake);
            continue;
        };
        return result;
    }
    unreachable;
}

fn solveOnce(req: *Request, endpoint: Str, builder: Str, status_code: *u16) !u.V {
    const a = req.a;
    var random: [32]u8 = undefined;
    req.io.random(&random);
    const id = std.fmt.bytesToHex(random[0..16].*, .lower);
    const ref = std.fmt.bytesToHex(random[16..].*, .lower);
    const body = try req.encode(&ref, &id);
    var session = Session{ .req = req };
    defer session.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var ctl = try open(scratch.allocator(), endpoint);
    defer ctl.close();
    const posix = std.posix;
    const handler = posix.Sigaction{ .handler = .{ .handler = interrupt }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART };
    // SAFETY: sigaction copies the previous handlers before each defer.
    var old_int: posix.Sigaction = undefined;
    // SAFETY: sigaction initializes this value before restoration.
    var old_term: posix.Sigaction = undefined;
    if (active_socket.cmpxchgStrong(-1, ctl.fd, .acq_rel, .acquire) != null) return error.ConcurrentSolve;
    defer active_socket.store(-1, .release);
    posix.sigaction(.INT, &handler, &old_int);
    defer posix.sigaction(.INT, &old_int, null);
    posix.sigaction(.TERM, &handler, &old_term);
    defer posix.sigaction(.TERM, &old_term, null);
    try ctl.request(1, t.Control.Session, null, try Session.headers(a, &id, req.agents.count() != 0));
    try ctl.request(3, t.Control.Solve, body, "");
    var status = p.Encode{ .a = a };
    try status.put(t.StatusRequest.Ref, &ref);
    try ctl.request(5, t.Control.Status, status.data(), "");
    var result: ?u.V = null;
    var progress = @import("result.zig").Progress{
        .a = scratch.allocator(),
        .target = req.progress_name,
        .registry = &ctl.registry,
        .quiet = req.quiet,
    };
    errdefer status_code.* = ctl.registry.status orelse 0;
    errdefer progress.logs.finish(progress.target) catch {};
    while (!ctl.streams[1].done or !ctl.streams[2].done) {
        while (try session.pump(&ctl.streams[0].rpc)) try ctl.flush();
        try ctl.flush();
        try ctl.read();
        while (try ctl.h.next()) |raw| {
            defer ctl.h.finish(raw);
            const s = try ctl.accept(raw) orelse continue;
            while (try s.rpc.message()) |data| {
                defer H2.discard(&s.rpc.rx, data.len + 5);
                switch (s.rpc.id) {
                    1 => try session.receive(data),
                    3 => {
                        if (result != null) return error.DuplicateSolveResponse;
                        result = try @import("result.zig").metadata(req, data);
                    },
                    5 => try progress.report(data),
                    else => return error.InvalidStream,
                }
            }
        }
    }
    try progress.logs.finish(progress.target);
    var output = result orelse return error.MissingResult;
    if (req.check) return history(req, endpoint, &ref);
    try u.put(a, &output, "buildx.build.ref", .{ .string = try u.fmt(a, "{s}/{s}", .{ builder, &ref }) });
    return output;
}

// BuildKit v0.26.2 solver/llbsolver/solver.go records all frontend metadata
// in history. SolveResponse forwards only keys prefixed with "frontend.".
fn history(req: *Request, endpoint: Str, ref: Str) !u.V {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var ctl = try open(scratch.allocator(), endpoint);
    defer ctl.close();
    var body = p.Encode{ .a = scratch.allocator() };
    try body.put(t.BuildHistoryRequest.Ref, ref);
    try body.num(t.BuildHistoryRequest.EarlyExit, 1);
    const previous = active_socket.swap(ctl.fd, .acq_rel);
    defer active_socket.store(previous, .release);
    try ctl.request(1, t.Control.ListenBuildHistory, body.data(), "");
    var result: ?u.V = null;
    while (!ctl.streams[0].done) {
        try ctl.flush();
        try ctl.read();
        while (try ctl.h.next()) |raw| {
            defer ctl.h.finish(raw);
            const stream = try ctl.accept(raw) orelse continue;
            while (try stream.rpc.message()) |data| {
                defer H2.discard(&stream.rpc.rx, data.len + 5);
                if (try @import("lint.zig").historyRecord(req.a, data, ref)) |metadata| {
                    if (result != null) return error.DuplicateBuildHistory;
                    result = metadata;
                }
            }
        }
    }
    return result orelse error.MissingBuildHistory;
}
