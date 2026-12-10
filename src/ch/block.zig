const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const ArrayList = std.ArrayList;

const protocol = @import("protocol.zig");

const Column = @import("Column.zig");
const Writer = @import("Writer.zig");

pub const Block = @This();

columns: ArrayList(Column),
rows: usize,
allocator: Allocator,

pub fn init(allocator: Allocator) Block {
    return Block{
        .columns = .empty,
        .rows = 0,
        .allocator = allocator,
    };
}

pub fn addColumn(b: *Block, name: []const u8, type_str: []const u8) !void {
    const column = try Column.init(b.allocator, name, type_str);
    try b.columns.append(b.allocator, column);
}

pub fn deinit(self: *Block) void {
    for (self.columns) |*column| {
        self.allocator.free(column.name);
        self.allocator.free(column.type_name);

        column.lc_keys.clearRetainingCapacity();
        column.key_count = 0;

        self.allocator.free(column.data);
        self.allocator.free(column.array_offset);
        self.allocator.free(column.map_keys);
    }
    self.allocator.free(self.columns);
}

