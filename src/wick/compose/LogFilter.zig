// Foreground poll owns this state. Keep stdin in normal line mode so the
// shell's interrupt and editing keys still work. Never forward input to guests.
const std = @import("std");
const write = @import("../client.zig").writeAll;
const Source = @import("stream.zig").LogSource;
const Str = []const u8;
const Filter = @This();
extern "c" fn isatty(fd: c_int) c_int;

sources: []const Source,
selected: ?Str = null,
line: [65]u8 = @splat(0),
used: usize = 0,
overflow: bool = false,

pub fn available() bool {
    return isatty(0) == 1 and isatty(1) == 1;
}

pub fn intro() !void {
    try write(1, "  Logs · /SERVICE to focus · / for all · /? to list · press Enter\n");
}

pub fn visible(self: *const Filter, name: Str) bool {
    return std.mem.eql(u8, self.selected orelse return true, name);
}

fn command(self: *Filter) !void {
    const line = std.mem.trim(u8, self.line[0..self.used], " \r\t");
    defer {
        self.used = 0;
        self.overflow = false;
    }
    if (self.overflow) return write(1, "  Filter too long. Type /? for services.\n");
    if (line.len == 0) return;
    if (std.mem.eql(u8, line, "/")) {
        self.selected = null;
        return write(1, "  Showing all services\n");
    }
    if (std.mem.eql(u8, line, "/?")) {
        try intro();
        for (self.sources, 0..) |source, i| {
            if (!source.visible) continue;
            for (self.sources[0..i]) |prior| {
                if (std.mem.eql(u8, prior.service, source.service)) break;
            } else {
                try write(1, "  /");
                try write(1, source.service);
                try write(1, "\n");
            }
        }
        return;
    }
    for (self.sources) |source| {
        if (!source.visible) continue;
        if (line[0] != '/' or !std.mem.eql(u8, line[1..], source.service)) continue;
        self.selected = source.service;
        try write(1, "  Showing only ");
        try write(1, source.service);
        return write(1, " · / for all\n");
    }
    try write(1, "  Unknown filter. Type /? for services.\n");
}

pub fn read(self: *Filter, entry: *std.c.pollfd) !void {
    var bytes: [256]u8 = undefined;
    const n = std.c.read(0, &bytes, bytes.len);
    if (n < 0 and std.c.errno(-1) == .INTR) return;
    if (n <= 0) {
        entry.fd = -1;
        self.selected = null;
        return write(1, "  Filter closed · showing all services\n");
    }
    for (bytes[0..@intCast(n)]) |byte| {
        if (byte == '\n') {
            try self.command();
        } else if (self.used == self.line.len) {
            self.overflow = true;
        } else {
            self.line[self.used] = byte;
            self.used += 1;
        }
    }
}
