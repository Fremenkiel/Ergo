const std = @import("std");
const Allocator = std.mem.Allocator;

const compression = @import("compression/root.zig");
const Lz4 = compression.Lz4;
const Zstd = compression.Zstd;

pub const CompressedData = @This();

method: CompressionMethod,
uncompressed_size: usize,
compressed_size: usize,
data: []const u8,

pub fn deinit(c: *CompressedData, allocator: Allocator) void {
    if (c.method != .None) {
        allocator.free(c.data);
    }
}

pub const CompressError = Lz4.CompressError || Zstd.CompressError;

pub fn compress(allocator: Allocator, data: []const u8, method: CompressionMethod) CompressError!CompressedData {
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
        .ZSTD => {
            const compressed = try Zstd.compress(allocator, data);
            return CompressedData{
                .method = .ZSTD,
                .uncompressed_size = data.len,
                .compressed_size = compressed.len,
                .data = compressed,
            };
        }
    }
}

pub const DecompressError = Lz4.DecompressError || Zstd.DecompressError;

pub fn decompress(allocator: Allocator, compressed: []const u8, max_dst_size: usize, method: CompressionMethod) DecompressError!CompressedData {
    switch (method) {
        .None => {
            return CompressedData{
                .method = .None,
                .uncompressed_size = compressed.len,
                .compressed_size = compressed.len,
                .data = compressed,
            };
        },
        .LZ4 => {
            const data = try Lz4.decompress(allocator, compressed, max_dst_size);
            return CompressedData{
                .method = .LZ4,
                .uncompressed_size = compressed.len,
                .compressed_size = data.len,
                .data = data,
            };
        },
        .ZSTD => {
            const data = try Zstd.decompress(allocator, compressed, max_dst_size);
            return CompressedData{
                .method = .ZSTD,
                .uncompressed_size = compressed.len,
                .compressed_size = data.len,
                .data = data,
            };
        },
    }
}

pub const CompressionMethod = enum(u8) {
None = 0x02,
LZ4 = 0x82,
ZSTD = 0x90,
};
