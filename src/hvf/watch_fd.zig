// macOS 27.2 SDK sys/event.h. Closing the watched fd removes its filter.
const c = @import("std").c;

const interests = c.NOTE.WRITE | c.NOTE.ATTRIB | c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE;

// Keep each queue on a single event ABI. Immediate drains require kevent64.
pub fn watch64(queue: c_int, fd: c_int, node_id: u64) !void {
    const change = [_]c.kevent64_s{.{
        .ident = @intCast(fd),
        .filter = c.EVFILT.VNODE,
        .flags = c.EV.ADD | c.EV.CLEAR,
        .fflags = interests,
        .data = 0,
        .udata = node_id,
        .ext = .{ 0, 0 },
    }};
    var unused: [1]c.kevent64_s = undefined;
    if (c.kevent64(queue, &change, 1, &unused, 0, .{}, null) != 0) return error.Watch;
}

pub fn watchFd(queue: c_int, fd: c_int, id: usize) !void {
    const change = [_]c.Kevent{.{
        .ident = @intCast(fd),
        .filter = c.EVFILT.VNODE,
        .flags = c.EV.ADD | c.EV.CLEAR,
        .fflags = interests,
        .data = 0,
        .udata = id,
    }};
    var unused: [1]c.Kevent = undefined;
    if (c.kevent(queue, &change, 1, &unused, 0, null) != 0) return error.Watch;
}
