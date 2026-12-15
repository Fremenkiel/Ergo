const std = @import("std");

pub const Client = @import("Client.zig");

test "run all ch module tests" {
    std.testing.refAllDecls(@This());

    // _ = @import("compression/root.zig");
    // _ = @import("BulkInsert.zig");
    // _ = @import("Column.zig");
    // _ = @import("CompressedData.zig");
    // _ = @import("Error.zig");
    // _ = @import("Reader.zig");
    // _ = @import("RetryStrategy.zig");
    // _ = @import("Stream.zig");
    // _ = @import("Writer.zig");
    // _ = @import("packet.zig");
    // _ = @import("protocol.zig");
    // _ = @import("types.zig");
}
