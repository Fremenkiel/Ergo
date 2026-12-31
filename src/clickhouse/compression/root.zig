const std = @import("std");

pub const Lz4 = @import("Lz4.zig");
pub const Zstd = @import("Zstd.zig");

const testing = std.testing;

test {
    testing.refAllDecls(@This());
}
