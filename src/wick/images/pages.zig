// Bounded, uninitialized scratch for full reads, inflate and fixed
// buffers. Never expose unwritten bytes. Free the original slice even
// if only a prefix is used. Avoid safety fills on allocation and release.
const std = @import("std");

pub fn allocPages(size: usize) ![]u8 {
    std.debug.assert(size > 0);
    const ptr = std.heap.page_allocator.rawAlloc(size, .of(u8), @returnAddress()) orelse return error.OutOfMemory;
    return ptr[0..size];
}

pub fn freePages(bytes: []u8) void {
    std.heap.page_allocator.rawFree(bytes, .of(u8), @returnAddress());
}
