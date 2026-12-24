const std = @import("std");

// Devicetree v0.4 §5.3 FDT_PROP. Resolve the single private placeholder
// in each trusted build artifact at compile time. Linux 6.12.121
// drivers/of/fdt.c consumes /chosen/rng-seed before normal device setup.
pub fn seedGuest(io: std.Io, vm: anytype, comptime tree: []const u8) !void {
    const name = "wisp-rng";
    const size = 32;
    const strings = comptime std.mem.readInt(u32, tree[12..16], .big);
    const offset = comptime std.mem.indexOf(u8, tree[strings..], name ++ "\x00").?;
    const property = comptime blk: {
        @setEvalBranchQuota(100000);
        var header: [12]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], 3, .big);
        std.mem.writeInt(u32, header[4..8], size, .big);
        std.mem.writeInt(u32, header[8..12], @intCast(offset), .big);
        const index = std.mem.indexOf(u8, tree[0..strings], &header).?;
        const value = index + header.len;
        std.debug.assert(value + size <= strings);
        std.debug.assert(std.mem.indexOf(u8, tree[value..strings], &header) == null);
        break :blk value;
    };
    const copy = vm.ram[vm.dtb_address - @TypeOf(vm.*).ram_base ..][0..tree.len];
    try io.randomSecure(copy[property..][0..size]);
    @memcpy(copy[strings + offset ..][0..name.len], "rng-seed");
}
