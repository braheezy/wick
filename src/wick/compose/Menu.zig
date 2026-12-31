// Compose v5.8.1 cmd/formatter/shortcut.go. The foreground poll owner
// consumes shortcuts and restores the terminal before returning to the shell.
const std = @import("std");
const c = @import("c");
const write = @import("../client.zig").writeAll;
const Menu = @This();

saved: c.struct_termios,

pub const Action = enum { none, detach, watch, redraw };

pub fn open() !Menu {
    // SAFETY: tcgetattr initializes the attributes on success.
    var saved: c.struct_termios = undefined;
    if (c.tcgetattr(0, &saved) != 0) return error.ExpectedTerminal;
    var mode = saved;
    // Keep ISIG (Ctrl+C and Ctrl+Z), output processing and input translations.
    mode.c_lflag &= ~@as(c.tcflag_t, c.ICANON | c.ECHO);
    mode.c_cc[c.VMIN] = 1;
    mode.c_cc[c.VTIME] = 0;
    if (c.tcsetattr(0, c.TCSANOW, &mode) != 0) return error.RawMode;
    return .{ .saved = saved };
}

pub fn close(self: Menu) void {
    @import("../runtime/terminal.zig").restoreInput(self.saved);
}

pub fn intro(watching: bool) !void {
    try write(1, if (watching) "  w Disable Watch   d Detach\n" else "  w Enable Watch   d Detach\n");
}

pub fn read(entry: *std.c.pollfd) !Action {
    var key: u8 = 0;
    const count = c.read(0, &key, 1);
    if (count < 0 and std.c.errno(-1) == .INTR) return .none;
    if (count <= 0) {
        entry.fd = -1;
        return .none;
    }
    return switch (key) {
        'd' => .detach,
        'w' => .watch,
        '\r', '\n' => .redraw,
        else => .none,
    };
}
