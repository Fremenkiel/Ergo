const std = @import("std");
const mem = std.mem;

const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const Io = std.Io;
const StringHashMap = std.StringHashMap;

const types = @import("types.zig");
const protocol = @import("protocol.zig");
const packet = @import("packet.zig");

const Block = @import("Block.zig");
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

pub const FlushError = Block.Error || CompressedData.Error;

pub fn flush(b: *BulkInsert, writer: *Writer) FlushError!void {
    if (b.row_count == 0) return;

    try writer.writeVarInt(@backingInt(packet.ClientPacket.Data));
    try writer.writeString("");

    const serialized_data = try Block.serialize(b.allocator, &b.columns, b.row_count);
    defer b.allocator.free(serialized_data);

    try Block.writeBody(b.allocator, writer, serialized_data, .LZ4);

    try writer.flush();

    b.reset();
}

pub const AddValueError = WriteVarIntToListError || ParseIp4ToBytesError || Io.Writer.Error;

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

        try b.addArray(column, value.Array);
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

                // try b.writeVarIntToList(&column.map_keys, key_ptr.*.len);
                // try column.map_keys.appendSlice(b.allocator, key_ptr.*);

                const res = v.get(key_ptr.*) orelse unreachable;

                try data_writer.writer.writeUleb128(res.len);
                try data_writer.writer.writeAll(res);
                // try b.writeVarIntToList(&column.data, res.?.len);
                // try column.data.appendSlice(b.allocator, res.?);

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
            const ip_bytes = try parseIp4ToBytes(v);
            try data_writer.writer.writeAll(&ip_bytes);
        }
    }
}

pub const WriteVarIntToListError = Allocator.Error;

fn writeVarIntToList(b: *BulkInsert, list: *std.ArrayList(u8), value: u64) WriteVarIntToListError!void {
    try list.ensureUnusedCapacity(b.allocator, 10);

    var v = value;

    while (v >= 0x80) : (v >>= 7) {
        list.appendAssumeCapacity(
            @as(u8, @truncate(v)) | 0x80,
        );
    }

    list.appendAssumeCapacity(@intCast(v));
}

pub const AddArrayError = AddValueError;

fn addArray(b: *BulkInsert, column: *Column, values: []const Value) AddArrayError!void {
    for (values) |value| {
        try b.addValue(column, value);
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

pub const ParseIp4ToBytesError = error{
InvalidCharacter,
InvalidIP,
};

fn parseIp4ToBytes(ip: []const u8) ParseIp4ToBytesError![4]u8 {
    var bytes: [4]u8 = undefined;
    var current_octet: u16 = 0; // u16 prevents overflow when multiplying by 10
    var index: u8 = 3;

    for (ip) |c| {
        switch (c) {
            '.' => {
                if (index < 0) return ParseIp4ToBytesError.InvalidIP;
                bytes[index] = @as(u8, @intCast(current_octet));
                current_octet = 0;
                index -= 1;
            },
            '0'...'9' => {
                current_octet = current_octet * 10 + (c - '0');
                if (current_octet > 255) return ParseIp4ToBytesError.InvalidIP;
            },
            else => return ParseIp4ToBytesError.InvalidCharacter,
        }
    }

    if (index != 0) return ParseIp4ToBytesError.InvalidIP;
    bytes[0] = @as(u8, @intCast(current_octet));

    return bytes;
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
};
