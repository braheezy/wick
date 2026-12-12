// Wick control v1. A request is "1 OPC N\n" with a single ASCII run ID.
// Only fixed operations cross the console. Paths and volume names stay local.
const std = @import("std");

// Reserve one extra read in the agent for STOP after the final run.
pub const runs_max = 8;
comptime {
    std.debug.assert(runs_max <= 9);
}

pub const Mode = enum {
    RUN, // Isolated fixture.
    SRC, // Read-only source.
    BAD, // Fail exec after mounting the source.
    BLD, // Source and build volume.
    ERR, // Fail exec after mounting both.
    EDT, // Wait for an atomic edit before building.
    NET, // Build while exchanging UDP with the host-local service.
    LOC, // Same workload using guest loopback.
    WIN, // Windowed host HTTP broker.
    GET, // Host HTTP broker.
    TCP, // Guest TCP loopback control.
    FUL, // Exercise a full build volume.

    pub fn connected(self: Mode) bool {
        return self.host() or self == .LOC or self == .TCP;
    }

    pub fn host(self: Mode) bool {
        return self == .NET or self == .GET or self == .WIN;
    }

    pub fn volume(self: Mode) bool {
        return switch (self) {
            .BLD, .ERR, .EDT, .FUL, .NET, .LOC, .GET, .WIN, .TCP => true,
            .RUN, .SRC, .BAD => false,
        };
    }
};

pub const Request = struct {
    mode: Mode,
    id: u8,

    pub fn decode(frame: []const u8) !Request {
        if (frame.len != 8 or !std.mem.eql(u8, frame[0..2], "1 ") or
            frame[5] != ' ' or frame[7] != '\n' or !std.ascii.isDigit(frame[6]))
            return error.InvalidRequest;
        const mode = std.meta.stringToEnum(Mode, frame[2..5]) orelse return error.InvalidRequest;
        return .{ .mode = mode, .id = frame[6] };
    }

    pub fn encode(self: Request, output: []u8) !usize {
        std.debug.assert(std.ascii.isDigit(self.id));
        return (try std.fmt.bufPrint(output, "1 {s} {c}\n", .{ @tagName(self.mode), self.id })).len;
    }
};

comptime {
    for (std.enums.values(Mode)) |mode| std.debug.assert(@tagName(mode).len == 3);
}

test "Wick v1 operations round trip with fixed framing" {
    for (std.enums.values(Mode)) |mode| {
        var bytes: [8]u8 = undefined;
        const request = Request{ .mode = mode, .id = '3' };
        const len = try request.encode(&bytes);
        try std.testing.expectEqual(request, try Request.decode(bytes[0..len]));
    }
    for ([_][]const u8{ "", "1 BLD 0", "1 XXX 3\n", "2 RUN 1\n", "1 FUL x\n", "1 RUN 11\n" }) |bad| {
        try std.testing.expectError(error.InvalidRequest, Request.decode(bad));
    }
}
