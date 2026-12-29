const std = @import("std");
const mem = std.mem;

const Io = std.Io;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;

pub const Transaction = @This();

meta: Meta,
rows: std.ArrayList(Row),

pub const Error = Allocator.Error;

pub const empty: Transaction = .{
    .meta = .empty,
    .rows = .empty,
};

pub fn deinit(self: *Transaction, allocator: Allocator) void {
    self.meta.deinit(allocator);

    for (self.rows.items) |*row| { 
        row.deinit(allocator);
    }
    self.rows.deinit(allocator);
}

pub fn clearAndFree(self: *Transaction, allocator: Allocator) void {
    for (self.rows.items) |*row| { 
        for (row.columns.items) |*col| { 
            col.deinit(allocator);
        }
        row.columns.clearAndFree(allocator);
    }
    self.rows.clearAndFree(allocator);
}

pub fn copy(self: *Transaction, allocator: Allocator) Error!Transaction {
    var copy_rows: std.ArrayList(Row) = .empty;
    try copy_rows.ensureUnusedCapacity(allocator, self.rows.items.len);

    for (self.rows.items) |*row| {
        copy_rows.appendAssumeCapacity(try row.copy(allocator));
    }

    return .{
        .meta = try self.meta.copy(allocator),
        .rows = copy_rows,
    };
}

pub const Meta = struct {
    event_time: Io.Timestamp,
    transaction_id: u64,
    user_id: []const u8,
    ip_address: []const u8,

    pub const Error = Allocator.Error;

    pub const empty: @This() = .{
        .event_time = undefined,
        .transaction_id = undefined,
        .user_id = undefined,
        .ip_address = undefined,
    };

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        if (self.user_id.len > 0) allocator.free(self.user_id);
        if (self.ip_address.len > 0) allocator.free(self.ip_address);
    }

    pub fn copy(self: *@This(), allocator: Allocator) Meta.Error!@This() {
        return .{
            .event_time = self.event_time,
            .transaction_id = self.transaction_id,
            .user_id = try allocator.dupe(u8, self.user_id),
            .ip_address = try allocator.dupe(u8, self.ip_address),
        };
    }
};

pub const Action = enum(i8) {
insert = 1,
update = 2,
delete = 3,
};

pub const Row = struct {
    table_name: []const u8,
    action: Action,
    columns: std.ArrayList(ColumnChange),

    pub const Error = Allocator.Error;

    pub fn init(allocator: Allocator, table_namespace: []const u8, table_name: []const u8, action: Action, changes: ArrayList(ColumnChange)) Row.Error!@This() {
        return .{
            .table_name = try allocator.print("{s}.{s}", .{table_namespace, table_name}),
            .action = action,
            .columns = changes,
        };
    }

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        allocator.free(self.table_name);
        for (self.columns.items) |*col| { 
            col.deinit(allocator);
        }

        self.columns.clearAndFree(allocator);
        self.columns.deinit(allocator);
    }

    pub fn copy(self: *@This(), allocator: Allocator) Row.Error!@This() {
        var copy_columns: std.ArrayList(ColumnChange) = .empty;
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
};

pub const ColumnChange = struct {
    column_name: []const u8,
    old_value: ?[]const u8,
    new_value: ?[]const u8,
    has_changes: bool,
    is_key: bool,

    pub const Error = Allocator.Error;

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        allocator.free(self.column_name);
        if (self.old_value) |val| {
            allocator.free(val);
        }

        if (self.new_value) |val| {
            allocator.free(val);
        }
    }

    pub fn copy(self: *@This(), allocator: Allocator) ColumnChange.Error!@This() {
        return .{
            .column_name = try allocator.dupe(u8, self.column_name),
            .old_value = if (self.old_value) |old_value| try allocator.dupe(u8, old_value) else null,
            .new_value = if (self.new_value) |new_value| try allocator.dupe(u8, new_value) else null,
            .has_changes = self.has_changes,
            .is_key = self.is_key,
        };
    }
};
