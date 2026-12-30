// BuildKit v0.26.2 frontend/subrequests/lint/lint.go: ToResult and
// solver/llbsolver/solver.go: recordBuildHistory.
const std = @import("std");
const u = @import("../runtime/util.zig");
const p = @import("proto.zig");
const t = p.tags;

pub fn historyRecord(a: u.A, bytes: u.Str, ref: u.Str) !?u.V {
    if (try p.num(bytes, t.BuildHistoryEvent.type) != t.BuildHistoryEventType.COMPLETE) return null;
    const record = try p.get(bytes, t.BuildHistoryEvent.record);
    if (!u.eq(u8, try p.get(record, t.BuildHistoryRecord.Ref), ref)) {
        return error.UnexpectedBuildHistory;
    }
    var metadata = u.V{ .object = .empty };
    var rows = p.Decode{ .rest = record };
    while (try rows.next()) |row| {
        if (row.tag != t.BuildHistoryRecord.ExporterResponse) continue;
        const key = try p.get(row.data, 10);
        if (!u.is(key, "result.json", "result.txt") and
            !u.eq(u8, key, "result.statuscode")) continue;
        if (metadata.object.contains(key)) return error.DuplicateLintMetadata;
        try metadata.object.putNoClobber(a, try a.dupe(u8, key), .{
            .string = try a.dupe(u8, try p.get(row.data, 18)),
        });
    }
    return metadata;
}

const Outcome = struct {
    failed: bool,
    text: u.Str,
    message: ?u.Str,
};

fn outcome(a: u.A, metadata: u.V) !Outcome {
    const status = try u.field(metadata, "result.statuscode");
    if (!u.is(status, "0", "1")) return error.InvalidLintResult;
    const text = try u.field(metadata, "result.txt");
    const data = try u.parse(a, try u.field(metadata, "result.json"));
    if (data != .object) return error.InvalidLintResult;
    const message = if (u.get(data, "buildError")) |err|
        try u.field(err, "message")
    else
        null;
    if (message != null and u.eq(u8, status, "0")) return error.InvalidLintResult;
    return .{ .failed = u.eq(u8, status, "1"), .text = text, .message = message };
}

pub fn report(a: u.A, metadata: u.V) !bool {
    const result = try outcome(a, metadata);
    const diagnostic = @import("../progress/report.zig").diagnostic;
    if (result.text.len != 0) try diagnostic(2, result.text);
    if (!result.failed) try diagnostic(2, "Check complete, no warnings found.\n");
    if (result.message) |message| {
        try diagnostic(2, try u.fmt(a, "{s}\n", .{message}));
    }
    return result.failed;
}

test "lint history preserves status, warnings and frontend build errors" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var record = p.Encode{ .a = a };
    try record.put(t.BuildHistoryRecord.Ref, "ref");
    try record.pair(t.BuildHistoryRecord.ExporterResponse, "result.statuscode", "1");
    try record.pair(t.BuildHistoryRecord.ExporterResponse, "result.txt", "WARNING: FromAsCasing");
    try record.pair(t.BuildHistoryRecord.ExporterResponse, "result.json", "{\"buildError\":{\"message\":\"invalid instruction\"}}");
    var event = p.Encode{ .a = a };
    try event.num(t.BuildHistoryEvent.type, t.BuildHistoryEventType.COMPLETE);
    try event.put(t.BuildHistoryEvent.record, record.data());
    const metadata = (try historyRecord(a, event.data(), "ref")).?;
    const result = try outcome(a, metadata);
    try std.testing.expect(result.failed);
    try std.testing.expectEqualStrings("WARNING: FromAsCasing", result.text);
    try std.testing.expectEqualStrings("invalid instruction", result.message.?);
    try std.testing.expectError(error.UnexpectedBuildHistory, historyRecord(a, event.data(), "other"));
    const clean = try u.parse(a,
        \\{"result.statuscode":"0","result.txt":"","result.json":"{\"warnings\":null}"}
    );
    try std.testing.expect(!(try outcome(a, clean)).failed);
    try std.testing.expectError(error.MissingField, outcome(a, .{ .object = .empty }));
}

test "pinned BuildKit history event wire layout and malformed lint metadata" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // control.proto: COMPLETE=1, record=2, Ref=1, ExporterResponse=9.
    const entry = "\x4a\x16\x0a\x11result.statuscode\x12\x01" ++ "0";
    const record = "\x0a\x01r" ++ entry;
    const event = "\x08\x01\x12\x1b" ++ record;
    const metadata = (try historyRecord(a, event, "r")).?;
    try std.testing.expectEqualStrings("0", try u.field(metadata, "result.statuscode"));
    try std.testing.expectError(error.MissingField, outcome(a, metadata));
    try std.testing.expectEqual(null, try historyRecord(a, "\x08\x00", "r"));
    try std.testing.expectError(error.TruncatedProtobuf, historyRecord(a, event[0 .. event.len - 1], "r"));
    const duplicate = "\x08\x01\x12\x33" ++ record ++ entry;
    try std.testing.expectError(error.DuplicateLintMetadata, historyRecord(a, duplicate, "r"));
}
