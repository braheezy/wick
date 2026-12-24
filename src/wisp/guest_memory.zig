const std = @import("std");

/// Translates a range in a contiguous RAM region. A zero-length range may end at RAM's limit.
pub fn translate(
    ram: []u8,
    range: struct { base: u64, address: u64, size_bytes: usize },
) error{GuestAddressOutOfBounds}![]u8 {
    const offset = std.math.sub(u64, range.address, range.base) catch
        return error.GuestAddressOutOfBounds;
    if (offset > ram.len) return error.GuestAddressOutOfBounds;
    const index: usize = @intCast(offset);
    if (range.size_bytes > ram.len - index) return error.GuestAddressOutOfBounds;
    if (range.size_bytes > 0) {
        const last_byte_offset = range.size_bytes - 1;
        if (last_byte_offset > std.math.maxInt(u64) - range.address) {
            return error.GuestAddressOutOfBounds;
        }
    }
    return ram[index..][0..range.size_bytes];
}

test "guest translation bounds addresses before slicing" {
    // Check both ends of a region and a size that would overflow end-address arithmetic.
    var ram = [_]u8{ 1, 2, 3, 4 };
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 4 }, try translate(&ram, .{
        .base = 10,
        .address = 11,
        .size_bytes = 3,
    }));
    try std.testing.expectEqual(@as(usize, 0), (try translate(&ram, .{
        .base = 10,
        .address = 14,
        .size_bytes = 0,
    })).len);
    try std.testing.expectError(error.GuestAddressOutOfBounds, translate(&ram, .{
        .base = 10,
        .address = 9,
        .size_bytes = 1,
    }));
    try std.testing.expectError(error.GuestAddressOutOfBounds, translate(&ram, .{
        .base = 10,
        .address = 14,
        .size_bytes = 1,
    }));
    try std.testing.expectError(error.GuestAddressOutOfBounds, translate(&ram, .{
        .base = 10,
        .address = 11,
        .size_bytes = std.math.maxInt(usize),
    }));
    try std.testing.expectError(error.GuestAddressOutOfBounds, translate(&ram, .{
        .base = std.math.maxInt(u64),
        .address = std.math.maxInt(u64),
        .size_bytes = 2,
    }));
}
