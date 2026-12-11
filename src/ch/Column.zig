const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const StringHashMap = std.StringHashMap;
const ArrayList = std.ArrayList;

const types = @import("types.zig");

pub const Column = @This();

name: []const u8,
type_name: []const u8,
type: types.ClickHouseType,
lc_keys: StringHashMap(u16) = undefined,
key_count: u16 = 0,
array_offset: std.ArrayList(u8) = .empty,
map_keys: std.ArrayList(u8) = .empty,
offset_count: u64 = 0,
data: std.ArrayList(u8) = .empty,

pub const Error = types.ClickHouseType.Error;

pub fn init(allocator: Allocator, name: []const u8, type_str: []const u8) Error!Column {
    return .{
        .name = name,
        .type_name = type_str,
        .type = try types.ClickHouseType.fromStr(type_str),
        .lc_keys = StringHashMap(u16).init(allocator)
    };
}
