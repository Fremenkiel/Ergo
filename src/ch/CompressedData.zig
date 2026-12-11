const std = @import("std");
const Allocator = std.mem.Allocator;

const lz4 = @import("compression/lz4.zig");

pub const CompressedData = @This();

method: CompressionMethod,
uncompressed_size: usize,
compressed_size: usize,
data: []const u8,

pub const Error = lz4.CompressError;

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
            const compressed = try lz4.compress(allocator, data);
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
None = 0,
LZ4 = 1,
};
