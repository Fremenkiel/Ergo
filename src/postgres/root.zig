const std = @import("std");
const testing = std.testing;

const protocol = @import("protocol.zig");

pub const Client = @import("Client.zig");
pub const ServerPacket = protocol.ServerPacket;

test "tests:beforeAll" {
    testing.refAllDecls(@This());

    _ = @import("Error.zig");
    _ = @import("Parser.zig");
    _ = @import("Reader.zig");
    _ = @import("Sasl.zig");
    _ = @import("Stream.zig");
    _ = @import("Writer.zig");
    _ = @import("types.zig");
    _ = @import("protocol.zig");
}
