// Private point-to-point fixture. No gateway, DNS or forwarding.
pub const guest_mac = [6]u8{ 2, 0, 0, 0, 0, 2 };
pub const host_mac = [6]u8{ 2, 0, 0, 0, 0, 1 };
pub const guest = [4]u8{ 10, 73, 0, 2 };
pub const host = [4]u8{ 10, 73, 0, 1 };
pub const local = [4]u8{ 127, 0, 0, 1 };
pub const port = 19001;
pub const payload = 1024;
pub const rounds = 1024;
