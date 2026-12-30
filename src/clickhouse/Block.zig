const std = @import("std");
const mem = std.mem;

const ArrayList = std.ArrayList;
const Allocator = mem.Allocator;
const Io = std.Io;

const zity = @import("zity");

const CompressedData = @import("CompressedData.zig");
const Column = @import("Column.zig");
const Writer = @import("Writer.zig");

pub const Block = @This();

pub const Error = Writer.Error || Allocator.Error;

pub fn serialize(allocator: Allocator, columns: []const Column, row_count: usize) Error![]u8 {
    var arr = ArrayList(u8).empty;
    var aw = Io.Writer.Allocating.fromArrayList(allocator, &arr);
    defer aw.deinit();

    var writer = Writer.init(&aw.writer);

    try Block.writeInfo(&writer);


    if (row_count == 0) {
        // 2. Columns and rows
        try writer.writeVarInt(0); // num_columns = 0
        try writer.writeVarInt(0); // num_rows = 0
    } 
    else {
        // 2. Columns and rows
        try writer.writeVarInt(columns.len); // columns
        try writer.writeVarInt(row_count); // rows

        // 3. For each column
        for (columns) |col| {
            try writer.writeString(col.name);
            try writer.writeString(col.type_name);

            switch (col.type) {
                .LowCardinality => {
                    try writer.writeInt(u64, 1, .little);
                    try writer.writeInt(u64, @intCast(0x0601), .little);

                    try writer.writeInt(u64, col.lc_keys.count() + 1, .little);
                    try writer.writeString("");

                    for (col.lc_keys.keys()) |key| {
                        try writer.writeString(key);
                    }

                    try writer.writeInt(u64, row_count, .little);
                },
                .Array => {
                    try writer.writeAll(col.array_offset.items);
                },
                .Map => {
                    try writer.writeAll(col.array_offset.items);
                    try writer.writeAll(col.map_keys.items);
                },
                else => {}
            }
            try writer.writeAll(col.data.items);
        }
    }

    return aw.toOwnedSlice();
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

            const message = try allocator.alloc(u8, 9 + compressed.data.len);
            defer allocator.free(message);

            var fixed_writer = Io.Writer.fixed(message);
            var message_writer = Writer.init(&fixed_writer);

            try message_writer.writeByte(@backingInt(compression_method));
            try message_writer.writeInt(u32, @truncate(compressed.data.len + 9), .little); // compressed_size (INCLUDES the 9-byte header)
            try message_writer.writeInt(u32, @truncate(serialized_body.len), .little); // uncompressed_size
            try message_writer.writeAll(compressed.data);

            const checksum = zity.cityHash128(message);

            try writer.writeInt(u128, checksum, .little); // checksum
            try writer.writeAll(message);
        }
    }
}
