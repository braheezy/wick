// Docker Engine API v1.52 HealthConfig and Health. Durations on the
// wire are nanoseconds. The guest poll loop schedules whole milliseconds.
const std = @import("std");
const Str = []const u8;
const ms = std.time.ns_per_ms;
pub const max_ms = std.time.ms_per_day;
pub const Status = enum { starting, healthy, unhealthy };

pub const Config = struct {
    Test: ?[]const Str = null,
    Interval: u64 = 0,
    Timeout: u64 = 0,
    StartPeriod: u64 = 0,
    StartInterval: u64 = 0,
    Retries: u16 = 0,

    pub fn enabled(self: Config) bool {
        const args = self.Test orelse return false;
        return args.len != 0 and !std.mem.eql(u8, args[0], "NONE");
    }

    // Moby v28.5.1 daemon/commit.go merge. Keep the effective configuration
    // for inspect even if it has no runnable test or is explicitly disabled.
    pub fn effective(image: ?Config, override: ?Config) !?Config {
        if (image == null and override == null) return null;
        var config = override orelse Config{};
        const base = image orelse Config{};
        const test_argv = config.Test orelse &.{};
        if (test_argv.len == 0) config.Test = base.Test;
        inline for (.{ "Interval", "Timeout", "StartPeriod", "StartInterval", "Retries" }) |key| {
            if (@field(config, key) == 0) @field(config, key) = @field(base, key);
        }
        const args = config.Test orelse &.{};
        if (args.len != 0 and std.mem.eql(u8, args[0], "NONE")) {
            if (args.len != 1) return error.InvalidHealthTest;
            // A disabled image probe needs no guest timing budget.
            return config;
        }
        _ = try Timing.init(config);
        if (args.len == 0) return config;
        if (args.len < 2 or args.len > 33 or args[1].len == 0) return error.InvalidHealthTest;
        if (!std.mem.eql(u8, args[0], "CMD") and
            !(args.len == 2 and std.mem.eql(u8, args[0], "CMD-SHELL")))
            return error.InvalidHealthTest;
        var left: usize = test_max;
        for (args) |arg| {
            if (arg.len >= left) return error.InvalidHealthTest;
            if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidHealthTest;
            left -= arg.len + 1;
        }
        return config;
    }

    pub fn resolve(image: ?Config, override: ?Config) !?Config {
        const config = (try effective(image, override)) orelse return null;
        return if (config.enabled()) config else null;
    }
};

const test_max = 2048;
// Launch decoding borrows an image arena. Keep a pointer-free copy in the
// host slot for inspect, including when that slot moves during create.
pub const Stored = struct {
    config: Config = .{},
    bytes: [test_max]u8 = undefined,
    len: usize = 0,
    present: bool = false,
    disabled: bool = false,

    pub fn resolve(self: *Stored, image: ?Config, override: ?Config) !?Config {
        const cfg = (try Config.effective(image, override)) orelse {
            self.* = .{};
            return null;
        };
        self.save(cfg);
        return if (cfg.enabled()) cfg else null;
    }

    pub fn save(self: *Stored, cfg: Config) void {
        self.config = cfg;
        self.config.Test = null;
        self.len = 0;
        self.present = true;
        self.disabled = false;
        if (cfg.Test) |args| {
            self.disabled = args.len != 0 and std.mem.eql(u8, args[0], "NONE");
        }
        if (!cfg.enabled()) return;
        const args = cfg.Test.?;
        std.debug.assert(args.len <= 33);
        for (args) |arg| {
            std.debug.assert(arg.len < self.bytes.len - self.len);
            @memcpy(self.bytes[self.len..][0..arg.len], arg);
            self.len += arg.len;
            self.bytes[self.len] = 0;
            self.len += 1;
        }
    }

    pub fn load(self: *const Stored, args: *[33]Str) ?Config {
        if (!self.present) return null;
        var config = self.config;
        if (self.disabled) {
            config.Test = &.{"NONE"};
            return config;
        }
        if (self.len == 0) return config;
        std.debug.assert(self.len <= self.bytes.len);
        var iter = std.mem.splitScalar(u8, self.bytes[0 .. self.len - 1], 0);
        var n: usize = 0;
        while (iter.next()) |arg| : (n += 1) {
            std.debug.assert(n < args.len);
            args[n] = arg;
        }
        config.Test = args[0..n];
        return config;
    }
};

pub const Timing = struct {
    interval_ms: i32,
    timeout_ms: i32,
    start_ms: i32,
    initial_ms: i32,
    retries: u16,

    fn duration(ns: u64, fallback_ms: i32) !i32 {
        if (ns == 0) return fallback_ms;
        if (ns < ms or ns > max_ms * ms) return error.InvalidHealthDuration;
        return @intCast((ns + ms - 1) / ms);
    }

    pub fn init(cfg: Config) !Timing {
        return .{
            .interval_ms = try duration(cfg.Interval, 30000),
            .timeout_ms = try duration(cfg.Timeout, 30000),
            .start_ms = try duration(cfg.StartPeriod, 0),
            .initial_ms = try duration(cfg.StartInterval, 5000),
            .retries = if (cfg.Retries == 0) 3 else cfg.Retries,
        };
    }
};

pub const State = struct {
    Status: Status = .starting,
    FailingStreak: u32 = 0,

    pub fn record(self: *State, timing: Timing, elapsed_ms: i64, code: u8) void {
        if (code == 0) {
            self.* = .{ .Status = .healthy };
        } else if (self.Status != .starting or elapsed_ms >= timing.start_ms) {
            self.FailingStreak +|= 1;
            if (self.FailingStreak >= timing.retries) self.Status = .unhealthy;
        }
    }
};

test "health scheduling rounds up fractional milliseconds after checking bounds" {
    try std.testing.expectEqual(30000, try Timing.duration(0, 30000));
    try std.testing.expectEqual(101, try Timing.duration(100 * ms + 1, 30000));
    try std.testing.expectError(error.InvalidHealthDuration, Timing.duration(ms - 1, 30000));
    try std.testing.expectError(error.InvalidHealthDuration, Timing.duration(max_ms * ms + 1, 30000));
}

test "failure grace ends at first success and recovery clears the streak" {
    const t = std.testing;
    const timing = try Timing.init(.{ .StartPeriod = 200 * ms, .Retries = 2 });
    var state = State{};
    state.record(timing, 100, 1);
    try t.expectEqual(0, state.FailingStreak);
    state.record(timing, 110, 0);
    state.record(timing, 120, 1);
    try t.expectEqual(Status.healthy, state.Status);
    state.record(timing, 130, 124);
    try t.expectEqual(Status.unhealthy, state.Status);
    state.record(timing, 140, 0);
    try t.expectEqual(Status.healthy, state.Status);
    try t.expectEqual(0, state.FailingStreak);
}

test "image command inheritance, owned inspect data and explicit disable" {
    const t = std.testing;
    const base = Config{ .Test = &.{ "CMD", "true", "" }, .Interval = ms * 500 };
    var stored = Stored{};
    try t.expect(try stored.resolve(base, .{ .Retries = 4 }) != null);
    var args: [33]Str = undefined;
    const config = stored.load(&args).?;
    try t.expectEqual(4, config.Retries);
    try t.expectEqual(500 * ms, config.Interval);
    try t.expectEqualStrings("", config.Test.?[2]);
    try t.expect(try stored.resolve(base, .{ .Test = &.{"NONE"} }) == null);
    try t.expectEqual(0, stored.len);
    const disabled = stored.load(&args).?;
    try t.expectEqualStrings("NONE", disabled.Test.?[0]);
    try t.expectEqual(500 * ms, disabled.Interval);
    try t.expect(try stored.resolve(null, null) == null);
    try t.expect(stored.load(&args) == null);
    try t.expectError(error.InvalidHealthDuration, Config.resolve(base, .{ .Timeout = 1 }));
    try t.expectError(error.InvalidHealthTest, Config.resolve(null, .{ .Test = &.{"CMD"} }));
}

// Inspection preserves the effective disabled and timing-only settings,
// while no guest probe is scheduled for either configuration.
test "disabled and timing-only health settings remain inspectable" {
    const t = std.testing;
    const base = Config{ .Test = &.{ "CMD-SHELL", "true" }, .Interval = 500 * ms };
    var stored = Stored{};
    var args: [33]Str = undefined;
    try t.expect(stored.load(&args) == null);
    const disabled = (try Config.effective(base, .{ .Test = &.{"NONE"} })).?;
    stored.save(disabled);
    try t.expectEqual(0, stored.len);
    const inspected = stored.load(&args).?;
    try t.expectEqualStrings("NONE", inspected.Test.?[0]);
    try t.expectEqual(500 * ms, inspected.Interval);
    try t.expect(try Config.resolve(base, disabled) == null);
    const unsupported = Config{ .Test = base.Test, .Interval = max_ms * ms + ms };
    try t.expect(try Config.resolve(unsupported, .{ .Test = &.{"NONE"} }) == null);

    const timing = (try Config.effective(null, .{ .Timeout = 50 * ms })).?;
    stored.save(timing);
    try t.expect(stored.load(&args).?.Test == null);
    try t.expectEqual(50 * ms, stored.load(&args).?.Timeout);
    try t.expectEqual(0, stored.len);
    try t.expectError(error.InvalidHealthDuration, Config.effective(null, .{ .Timeout = 1 }));
    stored.save(base);
    try t.expect(stored.len != 0);
    try t.expectEqualStrings("CMD-SHELL", stored.load(&args).?.Test.?[0]);
}
