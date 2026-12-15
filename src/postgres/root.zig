const std = @import("std");
const testing = std.testing;

const packet = @import("packet.zig");

pub const Client = @import("Client.zig");
pub const ClientPacket = packet.ClientPacket;
pub const ServerPacket = packet.ServerPacket;

test "tests:beforeAll" {
    testing.refAllDecls(@This());

    _ = @import("Error.zig");
    _ = @import("Parser.zig");
    _ = @import("Reader.zig");
    _ = @import("Sasl.zig");
    _ = @import("Stream.zig");
    _ = @import("Writer.zig");
    _ = @import("protocol.zig");
    _ = @import("types.zig");
}
