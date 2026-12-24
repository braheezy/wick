//! Darwin adapter for the private libslirp v4.9.8 build. All allocated
//! pointers cross back into C and must be compatible with free(3).
const std = @import("std");
const c = std.c;
extern "c" fn strdup([*:0]const u8) ?[*:0]u8;

// Match the fail-fast allocation contract used by libslirp's unchecked
// g_malloc/g_realloc callers. A zero-size request releases the old buffer.
export fn wick_slirp_realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque {
    if (size == 0) {
        c.free(ptr);
        return null;
    }
    return c.realloc(ptr, size) orelse std.process.abort();
}

export fn wick_slirp_calloc(count: usize, size: usize) ?*anyopaque {
    if (count == 0 or size == 0) return null;
    return c.calloc(count, size) orelse std.process.abort();
}

export fn wick_slirp_strdup(input: ?[*:0]const u8) ?[*:0]u8 {
    return strdup(input orelse return null) orelse std.process.abort();
}

// src/dnssearch.c receives a NULL-terminated list from the host configuration.
export fn wick_slirp_strv_length(strings: [*:null]const ?[*:0]const u8) usize {
    return std.mem.len(strings);
}

// src/tcp_subr.c tcp_ctl treats zero as a failed guest-to-host exec request.
// Wick only configures host forwarding. Never launch processes for a guest.
export fn fork_exec(_: *anyopaque, _: [*:0]const u8) c_int {
    return 0;
}

const DebugKey = extern struct { key: [*:0]const u8, value: c_uint };

export fn wick_slirp_debug(s: [*:0]const u8, keys: [*]const DebugKey, count: usize) c_uint {
    var selected: c_uint = 0;
    var all: c_uint = 0;
    for (keys[0..count]) |key| all |= key.value;
    var invert = false;
    var tokens = std.mem.tokenizeAny(u8, std.mem.span(s), ":;, \t");
    while (tokens.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, "all")) invert = true;
        for (keys[0..count]) |key| {
            if (std.ascii.eqlIgnoreCase(token, std.mem.span(key.key))) selected |= key.value;
        }
    }
    return if (invert) all & ~selected else selected;
}
