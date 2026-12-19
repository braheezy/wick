// Compose spec 2109aa20513b6aa60c40c994b7b1496911734187, 05-services.md
// restart. Engine v1.52 HostConfig.RestartPolicy. Moby v28.5.1
// restartmanager/restartmanager.go, ShouldRestart and getBackoff.
const std = @import("std");
const Str = []const u8;
const Policy = @This();

pub const Mode = enum { no, always, @"unless-stopped", @"on-failure" };
pub const Wire = struct {
    Name: Str = "",
    MaximumRetryCount: u32 = 0,
};

mode: Mode = .no,
limit: u32 = 0,

pub fn parse(text: Str) !Policy {
    var parts = std.mem.splitScalar(u8, text, ':');
    const name = parts.next().?;
    if (name.len == 0) return error.InvalidRestartPolicy;
    const raw = parts.next() orelse return fromWire(.{ .Name = name });
    if (parts.next() != null or !std.mem.eql(u8, name, "on-failure"))
        return error.InvalidRestartPolicy;
    for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidRestartPolicy;
    const limit = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidRestartPolicy;
    return .{ .mode = .@"on-failure", .limit = limit };
}

pub fn fromWire(value: Wire) !Policy {
    const mode = if (value.Name.len == 0) Mode.no else std.meta.stringToEnum(Mode, value.Name) orelse return error.InvalidRestartPolicy;
    if (mode != .@"on-failure" and value.MaximumRetryCount != 0) return error.InvalidRestartPolicy;
    return .{ .mode = mode, .limit = value.MaximumRetryCount };
}

pub fn wire(self: Policy) Wire {
    return .{ .Name = @tagName(self.mode), .MaximumRetryCount = self.limit };
}

pub const Attempts = struct {
    count: u32 = 0,
    delay_ms: i32 = 0,

    // Explicit stops, setup failures and manual restarts bypass this path.
    pub fn next(self: *Attempts, policy: Policy, code: u8, uptime_ms: i64) ?i32 {
        switch (policy.mode) {
            .no => return null,
            .always, .@"unless-stopped" => {},
            .@"on-failure" => {
                if (code == 0 or (policy.limit != 0 and self.count >= policy.limit)) return null;
            },
        }
        self.count +|= 1;
        self.delay_ms = if (uptime_ms >= 10000 or self.delay_ms == 0)
            100
        else
            @min(self.delay_ms * 2, 60000);
        return self.delay_ms;
    }
};

test "bounded retries, successful exit, delay cap and stable run reset" {
    const t = std.testing;
    var attempts = Attempts{};
    const limited = try parse("on-failure:2");
    try t.expect(attempts.next(.{}, 1, 0) == null);
    try t.expect(attempts.next(limited, 0, 0) == null);
    try t.expectEqual(100, attempts.next(limited, 1, 0).?);
    try t.expectEqual(200, attempts.next(limited, 137, 0).?);
    try t.expect(attempts.next(limited, 1, 0) == null);
    for (0..20) |_| _ = attempts.next(try parse("always"), 0, 1);
    try t.expectEqual(60000, attempts.delay_ms);
    try t.expectEqual(100, attempts.next(try parse("unless-stopped"), 0, 10000).?);
    for ([_]Str{ "", "yes", "always:3", "on-failure:", "on-failure:-1", "on-failure:4294967296", "on-failure:1:2" }) |bad|
        try t.expectError(error.InvalidRestartPolicy, parse(bad));
    try t.expectError(error.InvalidRestartPolicy, fromWire(.{ .Name = "no", .MaximumRetryCount = 1 }));
}
