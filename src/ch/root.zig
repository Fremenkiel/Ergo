const std = @import("std");

pub const Client = @import("Client.zig");

test "run all ch module tests" {
    std.testing.refAllDecls(@This());
}
