const std = @import("std");
const mem = std.mem;

const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const Io = std.Io;
const StringHashMap = std.StringHashMap;

const types = @import("types.zig");
const protocol = @import("protocol.zig");

const Column = @import("Column.zig");
const CompressedData = @import("CompressedData.zig");
const Writer = @import("Writer.zig");

const batch_size: usize = 1000;

pub const BulkInsert = @This();

allocator: Allocator,

columns: [10]Column = Column.schema,

row_count: usize,

compression_method: CompressedData.CompressionMethod,

pub fn init(
allocator: Allocator
    ) BulkInsert {
    return .{
        .allocator = allocator,
        .row_count = 0,
        .compression_method = .LZ4,
    };
}

pub fn deinit(b: *BulkInsert) void {
    for (&b.columns) |*column| {
        column.data.deinit(b.allocator);
        column.lc_keys.deinit(b.allocator);
        column.map_keys.deinit(b.allocator);
        column.array_offset.deinit(b.allocator);
    }
}

pub const AddRowError = error{
ColumnCountMismatch,
} || AddValueError;

pub fn addRow(b: *BulkInsert, values: []const Value) AddRowError!bool {
    if (values.len != b.columns.len) return AddRowError.ColumnCountMismatch;

    for (values, 0..) |value, i| {
        try b.addValue(&b.columns[i], value);
    }

    b.row_count += 1;
    return b.row_count >= batch_size;
}

pub const FlushError = protocol.Data.SerializeError || protocol.Data.WriteError;

pub fn flush(b: *BulkInsert, writer: *Writer) FlushError!void {
    if (b.row_count == 0) return;

    try writer.writeVarInt(@backingInt(protocol.ClientPacket.Data));
    try writer.writeString("");

    var data = try protocol.Data.serialize(b.allocator, &b.columns, b.row_count);
    defer data.deinit(b.allocator);

    try data.write(b.allocator, writer, .LZ4);

    try writer.flush();

    b.reset();
}

pub const AddValueError = Io.net.Ip4Address.ParseError || Io.net.Ip6Address.ParseError || Io.Writer.Error || Allocator.Error;

fn addValue(b: *BulkInsert, column: *Column, value: Value) AddValueError!void {
    // Recursive element writes must retain access to column.data.
    if (value == .Array) {
        var offset_writer = Io.Writer.Allocating.fromArrayList(
            b.allocator,
            &column.array_offset,
        );
        defer column.array_offset = offset_writer.toArrayList();

        column.offset_count += value.Array.len;
        try offset_writer.writer.writeInt(u64, column.offset_count, .little);

        for (value.Array) |entry| {
            try b.addValue(column, entry);
        }

        return;
    }

    var data_writer = Io.Writer.Allocating.fromArrayList(
    b.allocator,
    &column.data,
    );
    defer column.data = data_writer.toArrayList();

    switch (value) {
        .UInt64 => |v| try data_writer.writer.writeInt(u64, v, .little),
        .String => |v| {
                try data_writer.writer.writeUleb128(v.len);
                try data_writer.writer.writeAll(v);
        },
        .LowCardinality => |v| { 
            const res = try column.lc_keys.getOrPut(b.allocator, v);

            if (!res.found_existing) res.value_ptr.* = @as(u16, @truncate(column.lc_keys.count()));

            try data_writer.writer.writeInt(u16, res.value_ptr.*, .little);
        },
        .DateTime64 => |v| try data_writer.writer.writeInt(i64, @intCast(v), .little),
        .Enum8 => |v| try data_writer.writer.writeInt(i8, v, .little),
        .Array => unreachable, // Handled before taking ownership of column.data.
        .Map => |v| {
            var map_keys_writer = Io.Writer.Allocating.fromArrayList(
            b.allocator,
            &column.map_keys,
            );
            defer column.map_keys = map_keys_writer.toArrayList();

            var it = v.keyIterator();
            while (it.next()) |key_ptr| {
                try map_keys_writer.writer.writeUleb128(key_ptr.*.len);
                try map_keys_writer.writer.writeAll(key_ptr.*);

                const res = v.get(key_ptr.*) orelse unreachable;

                try data_writer.writer.writeUleb128(res.len);
                try data_writer.writer.writeAll(res);

                column.offset_count += 1;
            }
            var offset_writer = Io.Writer.Allocating.fromArrayList(
                b.allocator,
                &column.array_offset,
            );
            defer column.array_offset = offset_writer.toArrayList();

            try offset_writer.writer.writeInt(u64, column.offset_count, .little);
        },
        .IPv4 => |v| {
            const ip = try Io.net.Ip4Address.parse(v, 0);
            try data_writer.writer.writeInt(u32, std.mem.readInt(u32, &ip.bytes, .big), .little);
        },
        .IPv6 => |v| {
            const ip = try Io.net.Ip6Address.parse(v, 0);
            try data_writer.writer.writeAll(&ip.bytes);
        }
    }
}

pub fn reset(b: *BulkInsert) void {
    for (&b.columns) |*column| {
        column.data.clearRetainingCapacity();
        column.array_offset.clearRetainingCapacity();
        column.map_keys.clearRetainingCapacity();
        column.offset_count = 0;
    }
    b.row_count = 0;
}

pub const Value = union(enum) {
    UInt64: u64,
    String: []const u8,
    LowCardinality: []const u8,
    DateTime64: i64,
    Enum8: i8,
    Array: []const Value,
    Map: StringHashMap([]const u8),
    IPv4: []const u8,
    IPv6: []const u8,
};
