const std = @import("std");
const log = std.log;

const Allocator = std.mem.Allocator;

const zstd = @import("zstd");

pub const Zstd = @This();

pub const CompressError = error{
CompressionFailed
} || Allocator.Error;

pub fn compress(allocator: Allocator, data: []const u8) CompressError![]u8 {
    const max_dst_size = zstd.ZSTD_compressBound(data.len);
    const compressed = try allocator.alloc(u8, max_dst_size);
    errdefer allocator.free(compressed);

    const result = zstd.ZSTD_compress(
    @constCast(data.ptr),
    data.len,
    @ptrCast(compressed.ptr),
    compressed.len,
    zstd.ZSTD_c_compressionLevel
);

    if (zstd.ZSTD_isError(result) != 0) {
        log.err("ZSTD compression failed: {s}", .{
            std.mem.span(zstd.ZSTD_getErrorName(result)),
        });
        return CompressError.CompressionFailed;
    }

    return allocator.realloc(compressed, result);
}

pub const DecompressError = error{
DecompressionFailed
} || Allocator.Error;

pub fn decompress(allocator: Allocator, compressed: []const u8, max_dst_size: usize) DecompressError![]u8 {
    const data = try allocator.alloc(u8, max_dst_size);
    errdefer allocator.free(data);

    const result = zstd.ZSTD_decompress(
        @ptrCast(data.ptr),
        @intCast(data.len),
        @ptrCast(compressed.ptr),
        @intCast(compressed.len),
    );

    if (zstd.ZSTD_isError(result) != 0) {
        log.err("ZSTD decompression failed: {s}", .{
            std.mem.span(zstd.ZSTD_getErrorName(result)),
        });
        return DecompressError.DecompressionFailed;
    }

    return allocator.realloc(data, @as(usize, @intCast(result)));
}

