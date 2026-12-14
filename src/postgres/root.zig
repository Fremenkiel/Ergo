const std = @import("std");
const testing = std.testing;

pub const Client = @import("Client.zig");

test "tests:beforeAll" {
    testing.refAllDecls(@This());

    _ = @import("Error.zig");
    _ = @import("Parser.zig");
    _ = @import("Reader.zig");
    _ = @import("Sasl.zig");
    _ = @import("Stream.zig");
    _ = @import("Writer.zig");
    _ = @import("packet.zig");
    _ = @import("protocol.zig");
    _ = @import("types.zig");
}
