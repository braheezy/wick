const std = @import("std");

/// Parse the fields needed for direct boot, per Linux Documentation/arch/arm64/booting.rst.
pub fn layout(image: []const u8, space_bytes: usize) !struct { offset: usize } {
    if (image.len < 64) return error.InvalidLinuxImage;
    if (!std.mem.eql(u8, image[56..60], "ARM\x64")) return error.InvalidLinuxImage;
    const offset = std.mem.readInt(u64, image[8..16], .little);
    const size_bytes = std.mem.readInt(u64, image[16..24], .little);
    const flags = std.mem.readInt(u64, image[24..32], .little);
    if (size_bytes == 0) return error.LegacyLinuxImage;
    if (flags & 1 != 0) return error.BigEndianLinuxImage;
    if (offset % 4 != 0) return error.UnalignedLinuxEntry;
    if (offset > space_bytes) return error.LinuxImageTooLarge;
    if (@max(size_bytes, image.len) > space_bytes - offset) return error.LinuxImageTooLarge;
    return .{ .offset = @intCast(offset) };
}

test "Linux Image placement accounts for the header's effective size" {
    var image: [64]u8 = @splat(0);
    @memcpy(image[56..60], "ARM\x64");
    std.mem.writeInt(u64, image[8..16], 0x80000, .little);
    std.mem.writeInt(u64, image[16..24], 0x10000, .little);
    try std.testing.expectEqual(@as(usize, 0x80000), (try layout(&image, 0x90000)).offset);
    try std.testing.expectError(error.LinuxImageTooLarge, layout(&image, 0x8ffff));
    try std.testing.expectError(error.InvalidLinuxImage, layout(image[0..32], 0x90000));
}
