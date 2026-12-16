const std = @import("std");
const mem = std.mem;

const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const Io = std.Io;
const StringHashMap = std.StringHashMap;

const types = @import("types.zig");
const protocol = @import("protocol.zig");
const packet = @import("packet.zig");

const Column = @import("Column.zig");
const CompressedData = @import("CompressedData.zig");
const Writer = @import("Writer.zig");

pub const BulkInsert = @This();

allocator: Allocator,
table: []const u8,
columns: [10]Column,
batch_size: usize,
row_count: usize,
compression_method: CompressedData.CompressionMethod,

pub fn init(
allocator: Allocator
    ) BulkInsert {
    return .{
        .allocator = allocator,
        .table = "entries",
        .batch_size = 1000,
        .row_count = 0,
        .compression_method = .LZ4,
        .columns = .{
            .init(allocator, "event_time", "DateTime64", .DateTime64),
            .init(allocator, "transaction_id", "UInt64", .UInt64),
            .init(allocator, "user_id", "String", .String),
            .init(allocator, "table_name", "LowCardinality(String)", .LowCardinality),
            .init(allocator, "action", "Enum8('INSERT' = 1, 'UPDATE' = 2, 'DELETE' = 3)", .Enum8),
            .init(allocator, "primary_keys", "Map(String, String)", .Map),
            .init(allocator, "changed_columns", "Array(String)", .Array),
            .init(allocator, "old_values", "Map(String, String)", .Map),
            .init(allocator, "new_values", "Map(String, String)", .Map),
            .init(allocator, "ip_address", "IPv4", .IPv4),
        },
    };
}

pub fn deinit(b: *BulkInsert) void {
    for (&b.columns) |*column| {
        column.data.clearRetainingCapacity();
        column.data.deinit(b.allocator);

        column.lc_keys.clearRetainingCapacity();
        column.lc_keys.deinit();

        column.map_keys.clearRetainingCapacity();
        column.map_keys.deinit(b.allocator);

        column.array_offset.clearRetainingCapacity();
        column.array_offset.deinit(b.allocator);
    }
    // b.allocator.free(b.columns);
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
    return b.row_count >= b.batch_size;
}

pub const FlushError = SerializeError || CompressedData.Error;

pub fn flush(b: *BulkInsert, writer: *Writer) FlushError!void {
    if (b.row_count == 0) return;

    try writer.writeVarInt(@intFromEnum(packet.ClientPacket.Data));
    try writer.writeString("");

    const serialized_data = try b.serialize();
    defer b.allocator.free(serialized_data);

    var compressed = try CompressedData.compress(
    b.allocator,
    serialized_data,
    b.compression_method,
    );
    defer compressed.deinit(b.allocator);

    try writer.writeAll(compressed.data);

    try writer.flush();

    b.reset();
}

pub const SerializeError = Writer.Error || Allocator.Error;

pub fn serialize(b: *BulkInsert) SerializeError![]u8 {
    var arr = ArrayList(u8).empty;
    var aw = Io.Writer.Allocating.fromArrayList(b.allocator, &arr);
    defer aw.deinit();

    var writer = Writer.init(&aw.writer);

    if (b.row_count > 0) {
        // 1. Block info
        try writer.writeVarInt(1); // field: is_overflows
        try writer.writeInt(u8, 0, .little); // is_overflows
        try writer.writeVarInt(2); // field: bucket_num
        try writer.writeInt(i32, -1, .little); // bucket_num
        try writer.writeVarInt(0); // END

        // 2. Columns and rows
        try writer.writeVarInt(b.columns.len); // columns
        try writer.writeVarInt(b.row_count); // rows

        // 3. For each column
        for (b.columns) |col| {
            try writer.writeString(col.name);
            try writer.writeString(col.type_name);

            switch (col.type) {
                .LowCardinality => {
                    try writer.writeInt(u64, 1, .little);
                    try writer.writeInt(u64, @intCast(0x0601), .little);
                    try writer.writeInt(u64, col.key_count, .little);
                    var it = col.lc_keys.keyIterator();
                    while (it.next()) |key_ptr| {
                        try writer.writeString(key_ptr.*);
                    }
                    try writer.writeInt(u64, b.row_count, .little);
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

    try protocol.EmptyBlock.Write(&writer);

    var final_arr = aw.toArrayList();
    return final_arr.toOwnedSlice(b.allocator);
}

pub const AddValueError = WriteVarIntToListError || ParseIp4ToBytesError;

fn addValue(b: *BulkInsert, column: *Column, value: Value) AddValueError!void {
    var buf: [8]u8 = undefined;
    switch (value) {
        .UInt64 => |v| { std.mem.writeInt(u64, &buf[0..8].*, v, .little); try column.data.appendSlice(b.allocator, buf[0..8]); },
        .String => |v| {
            try b.writeVarIntToList(&column.data, v.len);
            try column.data.appendSlice(b.allocator, v);
        },
        .LowCardinality => |v| { 
            const res = try column.lc_keys.getOrPut(v);

            if (!res.found_existing) { res.value_ptr.* = column.key_count; column.key_count += 1; }
            std.mem.writeInt(u16, &buf[0..2].*, res.value_ptr.*, .little);
            try column.data.appendSlice(b.allocator, buf[0..2]);
        },
        .DateTime64 => |v| { std.mem.writeInt(i64, &buf[0..8].*, @intCast(v), .little); try column.data.appendSlice(b.allocator, buf[0..8]); },
        .Enum8 => |v| { std.mem.writeInt(i8, &buf[0..1].*, v, .little); try column.data.appendSlice(b.allocator, buf[0..1]); },
        .Array => |v| {
            column.offset_count += v.len;
            std.mem.writeInt(u64, &buf[0..8].*, column.offset_count, .little);
            try column.array_offset.appendSlice(b.allocator, buf[0..8]);
            try b.addArray(column, v);
        },
        .Map => |v| {
            var it = v.keyIterator();
            while (it.next()) |key_ptr| {
                try b.writeVarIntToList(&column.map_keys, key_ptr.*.len);
                try column.map_keys.appendSlice(b.allocator, key_ptr.*);

                const res = v.get(key_ptr.*);

                try b.writeVarIntToList(&column.data, res.?.len);
                try column.data.appendSlice(b.allocator, res.?);

                column.offset_count += 1;
            }
            std.mem.writeInt(u64, &buf[0..8].*, column.offset_count, .little);
            try column.array_offset.appendSlice(b.allocator, buf[0..8]);
        },
        .IPv4 => |v| {
            const ip_bytes = try parseIp4ToBytes(v);
            try column.data.appendSlice(b.allocator, &ip_bytes);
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
