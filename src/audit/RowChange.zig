const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const schema = @import("../schema.zig");

pub const RowChange = @This();

table_name: []const u8,
action: Action,
columns: ArrayList(ColumnChange),

pub const Error = Allocator.Error;

pub const Action = enum(i8) {
    insert = 1,
    update = 2,
    delete = 3,
};

pub fn init(allocator: Allocator, table_namespace: []const u8, table_name: []const u8, action: Action, changes: ArrayList(ColumnChange)) Error!RowChange {
    return .{
        .table_name = try allocator.print("{s}.{s}", .{ table_namespace, table_name }),
        .action = action,
        .columns = changes,
    };
}

pub fn deinit(self: *RowChange, allocator: Allocator) void {
    allocator.free(self.table_name);
    for (self.columns.items) |*col| {
        col.deinit(allocator);
    }

    self.columns.clearAndFree(allocator);
    self.columns.deinit(allocator);
}

pub fn copy(self: *RowChange, allocator: Allocator) Error!RowChange {
    var copy_columns: ArrayList(ColumnChange) = .empty;
    try copy_columns.ensureUnusedCapacity(allocator, self.columns.items.len);

    for (self.columns.items) |*col| {
        copy_columns.appendAssumeCapacity(try col.copy(allocator));
    }

    return .{
        .table_name = try allocator.dupe(u8, self.table_name),
        .action = self.action,
        .columns = copy_columns,
    };
}

pub const ColumnChange = struct {
    column: schema.Column,
    old_value: ?[]const u8,
    new_value: ?[]const u8,
    has_changes: bool,

    pub const Error = Allocator.Error;

    pub fn initWithTable(allocator: Allocator, table: schema.Table) ColumnChange.Error!ArrayList(@This()) {
        var columns: ArrayList(@This()) = .empty;
        errdefer {
            for (columns.items) |*col| col.deinit(allocator);
            columns.deinit(allocator);
        }

        try columns.ensureUnusedCapacity(allocator, table.columns.items.len);

        for (table.columns.items) |col| {
            columns.appendAssumeCapacity(.{
                .column = try col.dupe(allocator),
                .old_value = null,
                .new_value = null,
                .has_changes = false,
            });
        }

        return columns;
    }

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        allocator.free(self.column.name);
        if (self.old_value) |val| {
            allocator.free(val);
        }

        if (self.new_value) |val| {
            allocator.free(val);
        }
    }

    pub fn copy(self: *@This(), allocator: Allocator) ColumnChange.Error!@This() {
        const column = try self.column.dupe(allocator);
        errdefer allocator.free(column.name);
        const old_value = if (self.old_value) |value| try allocator.dupe(u8, value) else null;
        errdefer if (old_value) |value| allocator.free(value);

        return .{
            .column = column,
            .old_value = old_value,
            .new_value = if (self.new_value) |new_value| try allocator.dupe(u8, new_value) else null,
            .has_changes = self.has_changes,
        };
    }
};

test "ColumnChange owns and copies column metadata and values" {
    const Test = struct {
        fn check(allocator: Allocator) !void {
            var table_columns = [_]schema.Column{
                .{ .name = "id", .is_key = true },
                .{ .name = "city", .is_key = false },
            };
            const table: schema.Table = .{
                .namespace = "public",
                .name = "addresses",
                .columns = .fromOwnedSlice(&table_columns),
            };
            var changes = try ColumnChange.initWithTable(allocator, table);
            defer {
                for (changes.items) |*change| change.deinit(allocator);
                changes.deinit(allocator);
            }

            try std.testing.expectEqual(@as(usize, 2), changes.items.len);
            for (changes.items, table_columns) |change, column| {
                try std.testing.expectEqualStrings(column.name, change.column.name);
                try std.testing.expectEqual(column.is_key, change.column.is_key);
                try std.testing.expect(change.column.name.ptr != column.name.ptr);
                try std.testing.expectEqual(null, change.old_value);
                try std.testing.expectEqual(null, change.new_value);
                try std.testing.expect(!change.has_changes);
            }

            const change = &changes.items[0];
            change.old_value = try allocator.dupe(u8, "1");
            change.new_value = try allocator.dupe(u8, "2");
            change.has_changes = true;
            var copied = try change.copy(allocator);
            defer copied.deinit(allocator);

            try std.testing.expectEqualStrings("id", copied.column.name);
            try std.testing.expect(copied.column.is_key);
            try std.testing.expect(copied.column.name.ptr != change.column.name.ptr);
            try std.testing.expectEqualStrings("1", copied.old_value.?);
            try std.testing.expectEqualStrings("2", copied.new_value.?);
            try std.testing.expect(copied.old_value.?.ptr != change.old_value.?.ptr);
            try std.testing.expect(copied.new_value.?.ptr != change.new_value.?.ptr);
            try std.testing.expect(copied.has_changes);

            var unchanged = try changes.items[1].copy(allocator);
            defer unchanged.deinit(allocator);
            try std.testing.expect(!unchanged.column.is_key);
            try std.testing.expectEqual(null, unchanged.old_value);
            try std.testing.expectEqual(null, unchanged.new_value);
            try std.testing.expect(!unchanged.has_changes);
        }
    };
    try Test.check(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Test.check, .{});
}

test "RowChange survives schema disposal and owns its copy" {
    const allocator = std.testing.allocator;
    var change = change: {
        var table: schema.Table = .{
            .namespace = try allocator.dupe(u8, "public"),
            .name = try allocator.dupe(u8, "addresses"),
            .columns = .empty,
        };
        defer table.deinit(allocator);
        try table.columns.append(allocator, .{
            .name = try allocator.dupe(u8, "id"),
            .is_key = true,
        });
        var columns = try ColumnChange.initWithTable(allocator, table);
        errdefer {
            for (columns.items) |*col| col.deinit(allocator);
            columns.deinit(allocator);
        }
        break :change try RowChange.init(allocator, table.namespace, table.name, .update, columns);
    };
    defer change.deinit(allocator);
    change.columns.items[0].old_value = try allocator.dupe(u8, "1");
    change.columns.items[0].new_value = try allocator.dupe(u8, "2");
    change.columns.items[0].has_changes = true;

    try std.testing.expectEqualStrings("public.addresses", change.table_name);
    try std.testing.expectEqualStrings("id", change.columns.items[0].column.name);

    var copied = try change.copy(allocator);
    defer copied.deinit(allocator);
    try std.testing.expectEqual(change.action, copied.action);
    try std.testing.expectEqualStrings(change.table_name, copied.table_name);
    try std.testing.expect(change.table_name.ptr != copied.table_name.ptr);
    try std.testing.expect(change.columns.items.ptr != copied.columns.items.ptr);
    try std.testing.expect(change.columns.items[0].column.name.ptr != copied.columns.items[0].column.name.ptr);
    try std.testing.expectEqualStrings("1", copied.columns.items[0].old_value.?);
    try std.testing.expectEqualStrings("2", copied.columns.items[0].new_value.?);
    try std.testing.expect(change.columns.items[0].old_value.?.ptr != copied.columns.items[0].old_value.?.ptr);
    try std.testing.expect(change.columns.items[0].new_value.?.ptr != copied.columns.items[0].new_value.?.ptr);
    try std.testing.expect(copied.columns.items[0].has_changes);
}
