// Wick pool v1 archive extension. "1 V A <slot>" serializes one request
// against volume and slot changes. B C pulls request bytes, B T pushes
// result bytes using the PIPE window. V + ends the transaction.
// Input is a verb byte, a NUL-terminated path and optionally a tar stream.
// A uploads a tar preserving numeric ownership; P uses default ownership.
// D unlinks one regular file for Compose watch. It never accepts a body.
// Output is a status byte, one JSON stat line and optionally a tar stream.
pub const limit = 16 * 1024 * 1024;
pub const path_max = 1024;
pub const entries_max = 4096;
