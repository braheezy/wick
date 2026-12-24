// macOS 27.2 SDK FSEvents/FSEvents.h (stream lifecycle, callback and event
// flags), CoreFoundation/CFArray.h and dispatch/queue.h (serial sync barrier).
// The caller owns a stable sink from before open until close returns. Only
// the owner's thread may flush or close. Neither may run on the delivery queue.
const Feed = @This();
const std = @import("std");
const sdk = @import("events");
const Queue = std.meta.Child(sdk.dispatch_queue_t);
const Flags = sdk.FSEventStreamEventFlags;
const max_events = 256;
const loss: Flags = sdk.kFSEventStreamEventFlagMustScanSubDirs |
    sdk.kFSEventStreamEventFlagUserDropped | sdk.kFSEventStreamEventFlagKernelDropped |
    sdk.kFSEventStreamEventFlagEventIdsWrapped | sdk.kFSEventStreamEventFlagRootChanged |
    sdk.kFSEventStreamEventFlagMount | sdk.kFSEventStreamEventFlagUnmount;
const create_flags: sdk.FSEventStreamCreateFlags = sdk.kFSEventStreamCreateFlagFileEvents |
    sdk.kFSEventStreamCreateFlagWatchRoot | sdk.kFSEventStreamCreateFlagNoDefer;

stream: std.meta.Child(sdk.FSEventStreamRef),
queue: Queue,

comptime {
    // FSEvents.h packs the context to two-byte alignment even on ARM64.
    const Context = sdk.FSEventStreamContext;
    std.debug.assert(@sizeOf(Context) == 40);
    std.debug.assert(@alignOf(Context) == 2);
    std.debug.assert(@offsetOf(Context, "info") == 8);
    std.debug.assert(@sizeOf(Flags) == 4);
    std.debug.assert(@sizeOf(sdk.FSEventStreamEventId) == 8);
    std.debug.assert(create_flags & sdk.kFSEventStreamCreateFlagUseCFTypes == 0);
}

pub fn open(path: [:0]const u8, sink: anytype) !Feed {
    const feed = try schedule(path, sink);
    errdefer feed.invalidate();
    if (sdk.FSEventStreamStart(feed.stream) == 0) return error.StreamStart;
    return feed;
}

fn schedule(path: [:0]const u8, sink: anytype) !Feed {
    const root = sdk.CFStringCreateWithFileSystemRepresentation(null, path.ptr) orelse
        return error.InvalidRoot;
    defer sdk.CFRelease(root);
    var value: ?*const anyopaque = root;
    const roots = sdk.CFArrayCreate(null, &value, 1, &sdk.kCFTypeArrayCallBacks) orelse
        return error.CreateRoots;
    defer sdk.CFRelease(roots);
    const queue = sdk.dispatch_queue_create("wisp.scale", null) orelse return error.CreateQueue;
    errdefer sdk.dispatch_release(.{ ._dq = queue });

    // Create copies the context. Its info points directly to the sink, so
    // moving the Feed value never invalidates the address seen by a callback.
    var context = sdk.FSEventStreamContext{ .info = sink };
    const stream = sdk.FSEventStreamCreate(
        null,
        Receiver(@TypeOf(sink)).receive,
        &context,
        roots,
        sdk.kFSEventStreamEventIdSinceNow,
        0.001,
        create_flags,
    ) orelse return error.CreateStream;
    sdk.FSEventStreamSetDispatchQueue(stream, queue);
    return .{ .stream = stream, .queue = queue };
}

pub fn flush(self: Feed, snapshot: anytype) void {
    const Snapshot = @TypeOf(snapshot);
    const Callback = struct {
        fn take(info: ?*anyopaque) callconv(.c) void {
            const target: Snapshot = @ptrCast(@alignCast(info.?));
            target.take();
        }
    };
    sdk.FSEventStreamFlushSync(self.stream);
    sdk.dispatch_sync_f(self.queue, snapshot, Callback.take);
}

pub fn close(self: Feed) void {
    sdk.FSEventStreamStop(self.stream);
    self.invalidate();
}

// A failed Start also requires invalidation but must never call Stop.
// Drain already submitted callbacks before the owner reclaims the sink.
fn invalidate(self: Feed) void {
    sdk.FSEventStreamInvalidate(self.stream);
    sdk.FSEventStreamRelease(self.stream);
    sdk.dispatch_sync_f(self.queue, null, joined);
    sdk.dispatch_release(.{ ._dq = self.queue });
}

fn joined(_: ?*anyopaque) callconv(.c) void {}

fn Receiver(comptime Sink: type) type {
    return struct {
        fn receive(
            _: sdk.ConstFSEventStreamRef,
            info: ?*anyopaque,
            count: usize,
            paths: ?*anyopaque,
            flags: [*c]const Flags,
            _: [*c]const sdk.FSEventStreamEventId,
        ) callconv(.c) void {
            const sink: Sink = @ptrCast(@alignCast(info.?));
            if (count == 0) return;
            if (count > max_events or paths == null or flags == null) return sink.hint(null);
            // Without UseCFTypes the framework lends a char ** for this call.
            const names: [*]const ?[*]const u8 = @ptrCast(@alignCast(paths.?));
            for (0..count) |index| {
                if (flags[index] & loss != 0) return sink.hint(null);
                const path = names[index] orelse return sink.hint(null);
                for (0..sdk.PATH_MAX) |len| {
                    if (path[len] != 0) continue;
                    sink.hint(path[0..len]);
                    break;
                } else return sink.hint(null);
            }
        }
    };
}

const TestSink = struct {
    delivered: usize = 0,
    lost: usize = 0,

    fn hint(self: *TestSink, path: ?[]const u8) void {
        if (path) |name| {
            std.debug.assert(std.mem.eql(u8, name, "/tree/pkg1/part0"));
            self.delivered += 1;
        } else self.lost += 1;
    }
};

test "bound delivery before inspecting the batch and require terminated paths" {
    const receive = Receiver(*TestSink).receive;
    var sink = TestSink{};
    var names: [max_events]?[*]const u8 = @splat("/tree/pkg1/part0");
    const flags: [max_events]Flags = @splat(0);
    receive(null, &sink, max_events, &names, &flags, null);
    try std.testing.expectEqual(max_events, sink.delivered);
    try std.testing.expectEqual(0, sink.lost);

    receive(null, &sink, max_events + 1, &names, &flags, null);
    const unterminated: [sdk.PATH_MAX]u8 = @splat('x');
    names[0] = &unterminated;
    receive(null, &sink, 1, &names, &flags, null);
    names[0] = null;
    receive(null, &sink, 1, &names, &flags, null);
    try std.testing.expectEqual(max_events, sink.delivered);
    try std.testing.expectEqual(3, sink.lost);
}

test "invalidating a scheduled stream joins pending delivery even without fseventsd" {
    const Replay = struct {
        sink: TestSink = .{},
        entered: sdk.dispatch_semaphore_t,
        proceed: sdk.dispatch_semaphore_t,

        fn deliver(info: ?*anyopaque) callconv(.c) void {
            const run: *@This() = @ptrCast(@alignCast(info.?));
            _ = sdk.dispatch_semaphore_signal(run.entered);
            const deadline = sdk.dispatch_time(sdk.DISPATCH_TIME_NOW, 2 * std.time.ns_per_s);
            if (sdk.dispatch_semaphore_wait(run.proceed, deadline) != 0) return;
            var names: [3]?[*]const u8 = @splat("/tree/pkg1/part0");
            const flags = [_]Flags{ 0, sdk.kFSEventStreamEventFlagKernelDropped, 0 };
            Receiver(*TestSink).receive(null, &run.sink, names.len, &names, &flags, null);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    for (0..8) |_| {
        const entered = sdk.dispatch_semaphore_create(0) orelse return error.CreateSemaphore;
        defer sdk.dispatch_release(.{ ._dsema = entered });
        const proceed = sdk.dispatch_semaphore_create(0) orelse return error.CreateSemaphore;
        defer sdk.dispatch_release(.{ ._dsema = proceed });
        var run = Replay{ .entered = entered, .proceed = proceed };
        const feed = try schedule(path, &run.sink);
        sdk.dispatch_async_f(feed.queue, &run, Replay.deliver);
        const deadline = sdk.dispatch_time(sdk.DISPATCH_TIME_NOW, std.time.ns_per_s);
        const ready = sdk.dispatch_semaphore_wait(entered, deadline) == 0;
        _ = sdk.dispatch_semaphore_signal(proceed);
        feed.invalidate();
        try std.testing.expect(ready);
        try std.testing.expectEqual(1, run.sink.delivered);
        try std.testing.expectEqual(1, run.sink.lost);
    }
}
