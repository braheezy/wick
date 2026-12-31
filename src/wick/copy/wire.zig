// Wick pool v1 archive extension. "1 V A <slot>" serializes one request
// against volume and slot changes. B C pulls request bytes, B T pushes
// result bytes using the PIPE window. V + ends the transaction.
// Input is a verb byte, a NUL-terminated path and optionally a tar stream.
// A uploads a tar preserving numeric ownership; P uses default ownership.
// T reads the live slot's cgroup process table and returns + followed by JSON.
pub const top_limit = 192 * 1024;
// K freezes a live cgroup for an E snapshot and restores its previous state.
// E exports the root mount without any submounts. Its reply is + and raw tar.
// W restores Compose Watch file and directory modes and ustar mtimes.
// D unlinks one regular file and R removes an empty directory. Neither accepts a body.
// Output is a status byte, one JSON stat line and optionally a tar stream.
pub const limit = 16 * 1024 * 1024;
pub const path_max = 1024;
pub const entries_max = 4096;

// S path NUL, then little-endian size (u64), mtime seconds (u64),
// permission bits (u32), then exactly size bytes. One file per transaction.
pub const watch_max = 512 * 1024 * 1024;
pub const watch_header = 20;

pub fn validateWatch(header: *const [watch_header]u8, length: usize) !void {
    const mem = @import("std").mem;
    if (length < watch_header or length - watch_header > watch_max or
        mem.readInt(u64, header[0..8], .little) != length - watch_header or
        mem.readInt(u64, header[8..16], .little) > 0o77777777777 or
        mem.readInt(u32, header[16..20], .little) > 0o777) return error.BadWatchStream;
}
