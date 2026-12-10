const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;

const block = @import("block.zig");
const types = @import("types.zig");
const compression = @import("compression.zig");
const protocol = @import("protocol.zig");
const packet = @import("packet.zig");

const Column = @import("Column.zig");
const Value = @import("InsertValue.zig").Value;
const Writer = @import("Writer.zig");

pub const BulkInsert = @This();

allocator: Allocator,
table: []const u8,
columns: [10]Column,
batch_size: usize,
current_row: usize,
compression_method: compression.CompressionMethod,

pub fn init(
allocator: Allocator
    ) BulkInsert {
    return .{
        .allocator = allocator,
        .table = "entries",
        .batch_size = 1000,
        .current_row = 0,
        .compression_method = .LZ4,
        .columns = .{
            .init(allocator, "event_time", "DateTime64"),
            .init(allocator, "transaction_id", "UInt64"),
            .init(allocator, "user_id", "String"),
            .init(allocator, "table_name", "LowCardinality(String)"),
            .init(allocator, "action", "Enum8('INSERT' = 1, 'UPDATE' = 2, 'DELETE' = 3)"),
            .init(allocator, "primary_keys", "Map(String, String)"),
            .init(allocator, "changed_columns", "Array(String)"),
            .init(allocator, "old_values", "Map(String, String)"),
            .init(allocator, "new_values", "Map(String, String)"),
            .init(allocator, "ip_address", "IPv4"),
        },
    };
}

pub fn deinit(b: *BulkInsert) void {
    for (b.columns) |*column| {
        column.data.clearRetainingCapacity();
        column.data.deinit(b.allocator);

        column.lc_keys.clearRetainingCapacity();
        column.lc_keys.deinit();

        column.map_keys.clearRetainingCapacity();
        column.map_keys.deinit(b.allocator);

        column.array_offset.clearRetainingCapacity();
        column.array_offset.deinit(b.allocator);
    }
    b.allocator.free(b.columns);
}

pub const AddRowError = error{
ColumnCountMismatch,
} || AddValueError;

pub fn addRow(b: *BulkInsert, values: []const Value) AddRowError!bool {
    if (values.len != b.columns.len) return AddRowError.ColumnCountMismatch;

    for (values, 0..) |value, i| {
        try b.addValue(&b.columns[i], value);
    }

    b.current_row += 1;
    return b.current_row >= b.batch_size;
}

pub const FlushError = SerializeError || compression.CompressedData.Error;

pub fn flush(b: *BulkInsert, writer: *Writer) FlushError!void {
    if (b.current_row == 0) return;

    try writer.writeVarInt(@intFromEnum(packet.ClientPacket.Data));
    try writer.writeString("");

    if (b.compression_method != .None) {
        const serialized_data = try b.serialize();
        defer b.allocator.free(serialized_data);

        var compressed = try compression.CompressedData.compress(
        b.allocator,
        serialized_data,
        b.compression_method,
        );
        defer compressed.deinit(b.allocator);

        try writer.writeAll(compressed.data);
        // try w.writeAll(serialized_data);
    } else {
        const serialized_data = try b.serialize();
        defer b.allocator.free(serialized_data);

        try writer.writeAll(serialized_data);
    }

    try writer.flush();

    b.reset();
}

pub const SerializeError = Writer.Error || Allocator.Error;

pub fn serialize(b: *BulkInsert) SerializeError![]u8 {
    var arr = ArrayList(u8).empty;
    var aw = std.Io.Writer.Allocating.fromArrayList(b.allocator, &arr);
    defer aw.deinit();

    const writer = Writer.init(&aw.writer);

    // 1. Block info
    try writer.writeVarInt(1);
    try writer.writeInt(u8, 0, .little);
    try writer.writeVarInt(&aw.writer, 2);
    try writer.writeInt(i32, -1, .little);
    try writer.writeVarInt(&aw.writer, 0);

    // 2. Columns and rows
    try writer.writeVarInt(&aw.writer, b.columns.len);
    try writer.writeVarInt(&aw.writer, b.current_row);

    // 3. For each column
    for (b.columns) |col| {
        try writer.writeString(&aw.writer, col.name);
        try writer.writeString(&aw.writer, col.type_name);

        switch (col.type) {
            .LowCardinality => {
                try writer.writeInt(u64, 1, .little);
                try writer.writeInt(u64, @intCast(0x0601), .little);
                try writer.writeInt(u64, col.key_count, .little);
                var it = col.lc_keys.keyIterator();
                while (it.next()) |key_ptr| {
                    try writer.writeString(key_ptr.*);
                }
                try writer.writeInt(u64, b.current_row, .little);
                try writer.writeAll(col.data);
            },
            .Array => {
                try writer.writeAll(col.array_offset);
                try writer.writeAll(col.data);
            },
            .Map => {
                try writer.writeAll(col.array_offset);
                try writer.writeAll(col.map_keys);
                try writer.writeAll(col.data);
            },
            else => {
                try writer.writeAll(col.data);
            }
        }
    }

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
    var v = value;
    var buf: [10]u8 = undefined;
    var i: usize = 0;
    while (true) {
        var byte: u8 = @truncate(v);
        byte &= 0x7F;
        v >>= 7;
        if (v != 0) {
            byte |= 0x80;
            buf[i] = byte;
            i += 1;
        } else {
            buf[i] = byte;
            i += 1;
            break;
        }
    }
    try list.appendSlice(b.allocator, buf[0..i]);
}

pub const AddArrayError = AddValueError;

fn addArray(b: *BulkInsert, column: *Column, values: []const Value) AddArrayError!void {
    for (values) |value| {
        try b.addValue(column, value);
    }
}

fn reset(b: *BulkInsert) void {
    for (b.columns) |*column| {
        column.data.clearRetainingCapacity();
    }
    b.current_row = 0;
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

