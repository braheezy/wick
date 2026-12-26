// BuildKit v0.26.2 api/services/control/control.proto, StatusResponse.Vertex.
// A solve discovers vertices incrementally, so the count is never a denominator.
const std = @import("std");
const p = @import("../buildkit/proto.zig");
const Vertex = p.tags.Vertex;
const Str = []const u8;
const Build = @This();
const Phase = enum { pending, running, done, cached, failed };
const State = struct { number: u32, phase: Phase, operation: Str };
const limit = 16384;

pub const Sample = struct {
    step: u32,
    state: Phase,
    operation: Str,
    discovered: bool,
    observed: u32,
    running: u32,
    completed: u32,
    cached: u32,
    failed: u32,
    limited: bool,

    pub fn format(self: Sample, out: *std.Io.Writer) !void {
        try out.print("{d} done, {d} active, {d} cached", .{ self.completed, self.running, self.cached });
        if (self.failed != 0) try out.print(", {d} failed", .{self.failed});
        if (self.limited) try out.writeAll(", partial");
    }
};

seen: std.AutoHashMapUnmanaged([32]u8, State) = .empty,
running: u32 = 0,
completed: u32 = 0,
cached: u32 = 0,
failed: u32 = 0,
limited: bool = false,

// Return static labels only. Never copy stage names, image references or commands.
fn operation(name: Str) Str {
    const text = if (std.mem.findScalar(u8, name, ']')) |i| std.mem.trimStart(u8, name[i + 1 ..], " ") else name;
    for ([_]Str{ "RUN", "COPY", "ADD", "FROM", "WORKDIR" }) |key| {
        if (std.mem.eql(u8, std.mem.sliceTo(text, ' '), key)) return key;
    }
    if (std.mem.startsWith(u8, text, "exporting")) return "Export";
    if (std.mem.startsWith(u8, text, "load build context")) return "Context";
    if (std.mem.startsWith(u8, text, "load metadata")) return "Metadata";
    return "Step";
}

fn phase(data: Str) !Phase {
    if ((try p.get(data, Vertex.@"error")).len != 0) return .failed;
    if (try p.num(data, Vertex.cached) != 0) return .cached;
    if ((try p.field(data, Vertex.completed)).tag != 0) return .done;
    if ((try p.field(data, Vertex.started)).tag != 0) return .running;
    return .pending;
}

// VertexLog.vertex uses the same digest as Vertex.digest. Keep the
// solve-local number stable even when several operations run at once.
pub fn stepFor(self: *const Build, digest: Str) ?u32 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(digest, &hash, .{});
    const state = self.seen.get(hash) orelse return null;
    return state.number;
}

pub fn observe(self: *Build, arena: std.mem.Allocator, data: Str) !?Sample {
    const digest = try p.get(data, Vertex.digest);
    if (digest.len == 0) return null;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(digest, &hash, .{});
    const next = try phase(data);
    const existing = self.seen.getPtr(hash);
    if (existing == null and self.seen.count() == limit) {
        self.limited = true;
        return null;
    }
    const state = existing orelse blk: {
        const number = self.seen.count() + 1;
        const label = operation(try p.get(data, Vertex.name));
        const value = try self.seen.getOrPut(arena, hash);
        value.value_ptr.* = .{ .number = number, .phase = .pending, .operation = label };
        break :blk value.value_ptr;
    };
    // Ignore replayed snapshots and late starts. A final cache hit can
    // refine a completion without counting a second finished vertex.
    if (existing != null and @backingInt(next) <= @backingInt(state.phase)) return null;
    if (state.phase == .running) self.running -= 1;
    if (state.phase == .cached) self.cached -= 1;
    if (state.phase == .cached or state.phase == .done) self.completed -= 1;
    state.phase = next;
    if (next == .running) self.running += 1;
    if (next == .cached) self.cached += 1;
    if (next == .cached or next == .done) self.completed += 1;
    if (next == .failed) self.failed += 1;
    return .{ .step = state.number, .state = next, .operation = state.operation, .discovered = existing == null, .observed = self.seen.count(), .running = self.running, .completed = self.completed, .cached = self.cached, .failed = self.failed, .limited = self.limited };
}

test "BuildKit tracks parallel steps, replays and late cache hits without command text" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var build = Build{};
    var first = p.Encode{ .a = a };
    try first.put(Vertex.digest, "a");
    try first.put(Vertex.name, "[secret-stage 1/2] RUN echo secret");
    const pending = (try build.observe(a, first.data())).?;
    try t.expectEqualStrings("RUN", pending.operation);
    try t.expectEqual(0, pending.running);
    try t.expect(std.mem.find(u8, try std.json.Stringify.valueAlloc(a, pending, .{}), "secret") == null);
    try first.put(Vertex.started, "");
    try t.expectEqual(1, (try build.observe(a, first.data())).?.running);
    try t.expect(try build.observe(a, first.data()) == null);
    var second = p.Encode{ .a = a };
    try second.put(Vertex.digest, "b");
    try second.put(Vertex.started, "");
    try t.expectEqual(2, (try build.observe(a, second.data())).?.running);
    try t.expectEqual(1, build.stepFor("a").?);
    try t.expectEqual(2, build.stepFor("b").?);
    try t.expect(build.stepFor("other") == null);
    try first.put(Vertex.completed, "");
    try t.expectEqual(1, (try build.observe(a, first.data())).?.completed);
    try first.num(Vertex.cached, 1);
    const hit = (try build.observe(a, first.data())).?;
    try t.expect(hit.cached == 1 and hit.completed == 1 and hit.running == 1 and hit.observed == 2);
    try second.put(Vertex.@"error", "failure");
    const failed = (try build.observe(a, second.data())).?;
    try t.expect(failed.failed == 1 and failed.running == 0 and failed.completed == 1);
    try t.expectError(error.TruncatedProtobuf, build.observe(a, "\x0a\x08a"));
}
