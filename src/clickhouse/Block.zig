const std = @import("std");
const mem = std.mem;

const ArrayList = std.ArrayList;
const Allocator = mem.Allocator;
const Io = std.Io;

const zity = @import("zity");

const CompressedData = @import("CompressedData.zig");
const Writer = @import("Writer.zig");

pub const Block = @This();

pub const Error = Writer.Error || Allocator.Error;

pub fn serializeEmpty(allocator: Allocator) Error![]u8 {
    var arr = ArrayList(u8).empty;
    var aw = Io.Writer.Allocating.fromArrayList(allocator, &arr);
    defer aw.deinit();

    var writer = Writer.init(&aw.writer);

    try writeInfo(&writer);

    try writer.writeVarInt(0); // num_columns = 0
    try writer.writeVarInt(0); // num_rows = 0

    var final_arr = aw.toArrayList();
    return final_arr.toOwnedSlice(allocator);
}

pub fn writeInfo(writer: *Writer) Writer.Error!void {
    try writer.writeVarInt(1); // field: is_overflows
    try writer.writeInt(u8, 0, .little);
    try writer.writeVarInt(2); // field: bucket_num
    try writer.writeInt(i32, -1, .little);
    try writer.writeVarInt(0); // end of BlockInfo
}

pub const WriteBodyError = Error || CompressedData.Error;

pub fn writeBody(allocator: Allocator, writer: *Writer, serialized_body: []const u8, compression_method: CompressedData.CompressionMethod) WriteBodyError!void {
    switch (compression_method) {
        .None => try writer.writeAll(serialized_body),
        .LZ4 => {
            var compressed = try CompressedData.compress(
            allocator,
            serialized_body,
            compression_method,
            );
            defer compressed.deinit(allocator);

            var arr = ArrayList(u8).empty;
            var aw = Io.Writer.Allocating.fromArrayList(allocator, &arr);
            defer aw.deinit();

            var array_writer = Writer.init(&aw.writer);

            try array_writer.writeByte(@backingInt(compression_method));
            try array_writer.writeInt(u32, @truncate(compressed.data.len + 9), .little); // compressed_size (INCLUDES the 9-byte header)
            try array_writer.writeInt(u32, @truncate(serialized_body.len), .little); // uncompressed_size
            try array_writer.writeAll(compressed.data);

            const message = try aw.toOwnedSlice();
            defer allocator.free(message);

            const checksum = zity.cityHash128(message);

            try writer.writeInt(u128, checksum, .little); // checksum
            try writer.writeAll(message);
        }
    }
}
