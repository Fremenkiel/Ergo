const std = @import("std");

const Allocator = std.mem.Allocator;

const assert = std.debug.assert;

const lz4 = @import("lz4");

pub const Lz4 = @This();

pub const CompressError = error{
CompressionFailed,
} || Allocator.Error;

pub fn compress(allocator: Allocator, data: []const u8) CompressError![]u8 {
    const max_dst_size = lz4.LZ4_compressBound(@intCast(data.len));
    const compressed = try allocator.alloc(u8, @as(usize, @intCast(max_dst_size)));
    errdefer allocator.free(compressed);

    const result = lz4.LZ4_compress_default(
        @ptrCast(data.ptr),
        @ptrCast(compressed.ptr),
        @intCast(data.len),
        @intCast(compressed.len),
    );

    if (result <= 0) {
        std.log.err("LZ4 compression failed: {d}", .{result});
        return CompressError.CompressionFailed;
    }

    return allocator.realloc(compressed, @as(usize, @intCast(result)));
}

pub const DecompressError = error{
DecompressionFailed,
UnexpectedDecompressedSize,
} || Allocator.Error;

pub fn decompress(allocator: Allocator, compressed: []const u8, dst_size: usize) DecompressError![]u8 {
    const data = try allocator.alloc(u8, dst_size);
    errdefer allocator.free(data);

    const result = lz4.LZ4_decompress_safe(
        @ptrCast(compressed.ptr),
        @ptrCast(data.ptr),
        @intCast(compressed.len),
        @intCast(data.len),
    );

    if (result <= 0) {
        std.log.err("LZ4 decompression failed: {d}", .{result});
        return DecompressError.DecompressionFailed;
    }

    if (result != dst_size) return DecompressError.UnexpectedDecompressedSize;

    return data;
}
