const std = @import("std");
const Allocator = std.mem.Allocator;

const compression = @import("compression/root.zig");
const Lz4 = compression.Lz4;

pub const CompressedData = @This();

method: CompressionMethod,
uncompressed_size: usize,
compressed_size: usize,
data: []const u8,

pub const Error = Lz4.Error;

pub fn compress(allocator: Allocator, data: []const u8, method: CompressionMethod) Error!CompressedData {
    switch (method) {
        .None => {
            return CompressedData{
                .method = .None,
                .uncompressed_size = data.len,
                .compressed_size = data.len,
                .data = data,
            };
        },
        .LZ4 => {
            const compressed = try Lz4.compress(allocator, data);
            return CompressedData{
                .method = .LZ4,
                .uncompressed_size = data.len,
                .compressed_size = compressed.len,
                .data = compressed,
            };
        },
    }
}

pub fn deinit(c: *CompressedData, allocator: Allocator) void {
    if (c.method != .None) {
        allocator.free(c.data);
    }
}

pub const CompressionMethod = enum(u8) {
None = 0x02,
LZ4 = 0x82,
};
