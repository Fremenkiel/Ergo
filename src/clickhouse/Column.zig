const std = @import("std");
const mem = std.mem;
const array_hash_map = std.array_hash_map;

const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;

const types = @import("types.zig");

pub const Column = @This();

name: []const u8,
type_name: []const u8,
type: types.ClickHouseType,

lc_keys: array_hash_map.String(u16) = .empty,

array_offset: std.ArrayList(u8) = .empty,
map_keys: std.ArrayList(u8) = .empty,

offset_count: u64 = 0,

data: std.ArrayList(u8) = .empty,

pub const schema: [10]Column = .{
    .init("event_time", "DateTime64", .DateTime64),
    .init("transaction_id", "UInt64", .UInt64),
    .init("user_id", "String", .String),
    .init("table_name", "LowCardinality(String)", .LowCardinality),
    .init("action", "Enum8('INSERT' = 1, 'UPDATE' = 2, 'DELETE' = 3)", .Enum8),
    .init("primary_keys", "Map(String, String)", .Map),
    .init("changed_columns", "Array(String)", .Array),
    .init("old_values", "Map(String, String)", .Map),
    .init("new_values", "Map(String, String)", .Map),
    .init("ip_address", "IPv4", .IPv4),
};

pub fn init(name: []const u8, comptime type_str: []const u8, type_definition: types.ClickHouseType) Column {
    return .{
        .name = name,
        .type_name = type_str,
        .type = type_definition,
    };
}

