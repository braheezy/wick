const linux = @import("std").os.linux;

pub fn main() u8 {
    if (linux.getpid() != 1 or linux.getuid() != 65534) return 125;
    const output = "wick stdout\n";
    const diagnostic = "wick stderr\n";
    if (linux.write(1, output, output.len) != output.len) return 126;
    if (linux.write(2, diagnostic, diagnostic.len) != diagnostic.len) return 126;
    return 7;
}
