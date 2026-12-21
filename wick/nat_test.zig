//! Exercise the installed libslirp through the same callbacks as both VM helpers.
const std = @import("std");
const t = std.testing;
const Nat = @import("network/Nat.zig");
const publish = @import("network/publish.zig");

fn wake(_: *anyopaque) void {}

test "libslirp rejects a busy port, updates a live stack and releases listeners" {
    var context: u8 = 0;
    var nat = Nat{ .context = &context, .wake = wake };
    try nat.init();
    defer nat.deinit();

    var request = publish.Set{};
    request.entries[0] = .{ .host = 0, .guest = 8080 };
    request.len = 1;
    const first = try nat.acquire(request, null, false);
    try t.expect(first.entries[0].host != 0);
    try t.expectError(error.PortUnavailable, nat.acquire(first, null, false));
    try t.expectEqual(1, nat.users);

    const second = try nat.acquire(request, null, false);
    try t.expect(!second.conflicts(&first));
    nat.release(second);
    const rebound = try nat.acquire(second, null, false);
    nat.release(rebound);
    nat.release(first);
    try t.expect(nat.thread == null);

    const restarted = try nat.acquire(first, null, false);
    nat.release(restarted);
    try t.expect(!nat.failed.load(.acquire));
}

test "libslirp builder listener supports cleanup before and after activation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |activate| {
        var context: u8 = 0;
        var nat = Nat{ .context = &context, .wake = wake };
        try nat.init();
        defer nat.deinit();
        try t.expectError(error.InvalidSocketPath, nat.prepareBuilder(""));
        var buf: [104]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/{s}", .{
            tmp.sub_path, if (activate) "live" else "pending",
        });
        try nat.prepareBuilder(path);
        try t.expect(nat.listener >= 0 and nat.pending != null);
        if (activate) {
            try nat.activateBuilder();
            try t.expect(nat.pending == null and nat.thread != null);
            nat.stop();
            try t.expect(!nat.failed.load(.acquire));
        }
    }
}
