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
    const compressed = switch (method) {
        .None => data,
        .LZ4 => try Lz4.compress(allocator, data),
        .ZSTD => try Zstd.compress(allocator, data),
    };

    return CompressedData{
        .method = method,
        .uncompressed_size = data.len,
        .compressed_size = compressed.len,
        .data = compressed,
    };
}

pub const DecompressError = Lz4.DecompressError || Zstd.DecompressError;

pub fn decompress(allocator: Allocator, compressed: []const u8, dst_size: usize, method: CompressionMethod) DecompressError!CompressedData {
    const data = switch (method) {
        .None => compressed,
        .LZ4 => try Lz4.decompress(allocator, compressed, dst_size),
        .ZSTD => try Zstd.decompress(allocator, compressed, dst_size),
    };

    return CompressedData{
        .method = method,
        .uncompressed_size = data.len,
        .compressed_size = compressed.len,
        .data = data,
    };
}

pub const CompressionMethod = enum(u8) {
None = 0x02,
LZ4 = 0x82,
ZSTD = 0x90,
};

const testing = std.testing;

test "compressedData: ensude correct compress (none)" {
    const str = "Cogito, ergo sum";

    const allocator = testing.allocator;

    var result = try compress(allocator, str, .None);
    defer result.deinit(allocator);

    try testing.expectEqual(.None, result.method);
    try testing.expectEqualSlices(u8, str, result.data);
    try testing.expectEqual(str.len, result.uncompressed_size);
    try testing.expectEqual(str.len, result.compressed_size);
}

test "compressedData: ensude correct compress (LZ4)" {
    const control = "f001436f6769746f2c206572676f2073756d";
    const str = "Cogito, ergo sum";

    const allocator = testing.allocator;

    var buffer: [control.len / 2]u8 = undefined;
    const data = try std.fmt.hexToBytes(&buffer, control);

    var result = try compress(allocator, str, .LZ4);
    defer result.deinit(allocator);

    try testing.expectEqual(.LZ4, result.method);
    try testing.expectEqualSlices(u8, data, result.data);
    try testing.expectEqual(str.len, result.uncompressed_size);
    try testing.expectEqual(data.len, result.compressed_size);
}

test "compressedData: ensure correct compress (ZSTD)" {
    const control = "28b52ffd2010810000436f6769746f2c206572676f2073756d";
    const str = "Cogito, ergo sum";

    const allocator = testing.allocator;

    var buffer: [control.len / 2]u8 = undefined;
    const data = try std.fmt.hexToBytes(&buffer, control);

    var result = try compress(allocator, str, .ZSTD);
    defer result.deinit(allocator);

    try testing.expectEqual(.ZSTD, result.method);
    try testing.expectEqualSlices(u8, data, result.data);
    try testing.expectEqual(str.len, result.uncompressed_size);
    try testing.expectEqual(data.len, result.compressed_size);
}

test "compressedData: ensude correct decompress (none)" {
    const str = "Cogito, ergo sum";

    const allocator = testing.allocator;

    var result = try decompress(allocator, str, str.len, .None);
    defer result.deinit(allocator);

    try testing.expectEqual(.None, result.method);
    try testing.expectEqualSlices(u8, str, result.data);
    try testing.expectEqual(str.len, result.uncompressed_size);
    try testing.expectEqual(str.len, result.compressed_size);
}

test "compressedData: ensude correct decompress (LZ4)" {
    const control = "Cogito, ergo sum";
    const str = "f001436f6769746f2c206572676f2073756d";

    const allocator = testing.allocator;

    var buffer: [str.len / 2]u8 = undefined;
    const data = try std.fmt.hexToBytes(&buffer, str);

    var result = try decompress(allocator, data, control.len, .LZ4);
    defer result.deinit(allocator);

    try testing.expectEqual(.LZ4, result.method);
    try testing.expectEqualSlices(u8, control, result.data);
    try testing.expectEqual(control.len, result.uncompressed_size);
    try testing.expectEqual(data.len, result.compressed_size);
}

test "compressedData: ensure correct decompress (ZSTD)" {
    const control = "Cogito, ergo sum";
    const str = "28b52ffd2010810000436f6769746f2c206572676f2073756d";

    const allocator = testing.allocator;

    var buffer: [str.len / 2]u8 = undefined;
    const data = try std.fmt.hexToBytes(&buffer, str);

    var result = try decompress(allocator, data, control.len, .ZSTD);
    defer result.deinit(allocator);

    try testing.expectEqual(.ZSTD, result.method);
    try testing.expectEqualSlices(u8, control, result.data);
    try testing.expectEqual(control.len, result.uncompressed_size);
    try testing.expectEqual(data.len, result.compressed_size);
}

test "compressedData: ensude correct roundtrip (LZ4)" {
    const str = "Cogito, ergo sum";

    const allocator = testing.allocator;

    var data = try compress(allocator, str, .LZ4);
    defer data.deinit(allocator);

    var result = try decompress(allocator, data.data, data.uncompressed_size, .LZ4);
    defer result.deinit(allocator);

    try testing.expectEqualSlices(u8, str, result.data);
}

test "compressedData: ensure correct roundtrip (ZSTD)" {
    const str = "Cogito, ergo sum";

    const allocator = testing.allocator;

    var data = try compress(allocator, str, .ZSTD);
    defer data.deinit(allocator);

    var result = try decompress(allocator, data.data, data.uncompressed_size, .ZSTD);
    defer result.deinit(allocator);

    try testing.expectEqualSlices(u8, str, result.data);
}
