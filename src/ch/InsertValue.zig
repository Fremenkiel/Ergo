const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const StringHashMap = std.StringHashMap;

const Transaction = @import("../Transaction.zig");

const InsertValues = @This();

allocator: Allocator, 
primary_keys: StringHashMap([]const u8),
changed_columns: ArrayList(Value),
old_values: StringHashMap([]const u8),
new_values: StringHashMap([]const u8),

pub fn init(allocator: Allocator) !InsertValues {
    return .{
        .allocator = allocator,
        .primary_keys = StringHashMap([]const u8).init(allocator),
        .changed_columns = ArrayList(Value).empty,
        .old_values = StringHashMap([]const u8).init(allocator),
        .new_values = StringHashMap([]const u8).init(allocator),
    };
}

pub fn deinit(self: *InsertValues) void {
    self.primary_keys.deinit();
    self.changed_columns.deinit(self.allocator);

    self.old_values.clearAndFree();
    self.old_values.deinit();

    self.new_values.clearAndFree();
    self.new_values.deinit();
}

pub fn clearRetainingCapacity(self: *InsertValues) void {
    self.primary_keys.clearRetainingCapacity();
    self.changed_columns.clearRetainingCapacity();
    self.old_values.clearRetainingCapacity();
    self.new_values.clearRetainingCapacity();
}

pub fn parseRow(self: *InsertValues, row: Transaction.Row) !void {
    try self.changed_columns.ensureUnusedCapacity(self.allocator, row.columns.items.len);
    try self.old_values.ensureUnusedCapacity(@as(u32, @truncate(row.columns.items.len)));
    try self.new_values.ensureUnusedCapacity(@as(u32, @truncate(row.columns.items.len)));

    for (row.columns.items) |col| {
        const column_name = col.column_name;
        const old_value = col.old_value;
        const new_value = col.new_value;

        if (col.is_key) {
            if (old_value) |val| {
                try self.primary_keys.put(column_name, val);
            } else if (new_value) |val| {
                try self.primary_keys.put(column_name, val);
            }
        }

        if (!col.has_changes) continue;

        self.changed_columns.appendAssumeCapacity(.{ .String = column_name });

        if (old_value) |val| {
            self.old_values.putAssumeCapacity(column_name, val);
        }

        if (new_value) |val| {
            self.new_values.putAssumeCapacity(column_name, val);
        }
    }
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
