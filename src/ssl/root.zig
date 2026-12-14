const std = @import("std");

const ssl = @import("ssl.zig");

pub const SSL = ssl.SSL;
pub const TLS = ssl.TLS;

const testing = std.testing;

test {
    testing.refAllDecls(@This());
}
