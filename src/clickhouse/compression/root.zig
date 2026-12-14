const std = @import("std");

pub const Lz4 = @import("Lz4.zig");

const testing = std.testing;

test {
    testing.refAllDecls(@This());
}
