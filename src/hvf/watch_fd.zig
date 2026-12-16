// macOS 27.2 SDK sys/event.h. Closing the watched fd removes its filter.
const c = @import("std").c;

pub fn watchFd(queue: c_int, fd: c_int, id: usize) !void {
    const change = [_]c.Kevent{.{
        .ident = @intCast(fd),
        .filter = c.EVFILT.VNODE,
        .flags = c.EV.ADD | c.EV.CLEAR,
        .fflags = c.NOTE.WRITE | c.NOTE.ATTRIB | c.NOTE.DELETE | c.NOTE.RENAME | c.NOTE.REVOKE,
        .data = 0,
        .udata = id,
    }};
    var unused: [1]c.Kevent = undefined;
    if (c.kevent(queue, &change, 1, &unused, 0, null) != 0) return error.Watch;
}
