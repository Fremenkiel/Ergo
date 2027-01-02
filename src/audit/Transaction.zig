const std = @import("std");
const mem = std.mem;

const Io = std.Io;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const RowChange = @import("RowChange.zig");

pub const Transaction = @This();

meta: Meta,
changes: ArrayList(RowChange),

pub const Error = Allocator.Error;

pub const empty: Transaction = .{
    .meta = .empty,
    .changes = .empty,
};

pub fn deinit(self: *Transaction, allocator: Allocator) void {
    self.meta.deinit(allocator);

    for (self.changes.items) |*change| {
        change.deinit(allocator);
    }
    self.changes.deinit(allocator);
}

pub fn clearAndFree(self: *Transaction, allocator: Allocator) void {
    for (self.changes.items) |*change| {
        for (change.columns.items) |*col| {
            col.deinit(allocator);
        }
        change.columns.clearAndFree(allocator);
    }
    self.changes.clearAndFree(allocator);
}

pub fn copy(self: *Transaction, allocator: Allocator) Error!Transaction {
    var copy_changes: ArrayList(RowChange) = .empty;
    try copy_changes.ensureUnusedCapacity(allocator, self.changes.items.len);

    for (self.changes.items) |*change| {
        copy_changes.appendAssumeCapacity(try change.copy(allocator));
    }

    return .{
        .meta = try self.meta.copy(allocator),
        .changes = copy_changes,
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

test "Transaction owns and copies metadata and row changes" {
    const allocator = std.testing.allocator;
    var transaction: Transaction = .{
        .meta = .{
            .event_time = Io.Timestamp.fromNanoseconds(123),
            .transaction_id = 42,
            .user_id = "",
            .ip_address = "",
        },
        .changes = .empty,
    };
    defer transaction.deinit(allocator);
    transaction.meta.user_id = try allocator.dupe(u8, "user-42");
    transaction.meta.ip_address = try allocator.dupe(u8, "192.168.1.50");
    try transaction.changes.ensureUnusedCapacity(allocator, 1);
    transaction.changes.appendAssumeCapacity(try RowChange.init(allocator, "public", "addresses", .insert, .empty));

    var copied = try transaction.copy(allocator);
    defer copied.deinit(allocator);

    try std.testing.expectEqual(transaction.meta.event_time, copied.meta.event_time);
    try std.testing.expectEqual(transaction.meta.transaction_id, copied.meta.transaction_id);
    try std.testing.expectEqualStrings(transaction.meta.user_id, copied.meta.user_id);
    try std.testing.expectEqualStrings(transaction.meta.ip_address, copied.meta.ip_address);
    try std.testing.expect(transaction.meta.user_id.ptr != copied.meta.user_id.ptr);
    try std.testing.expect(transaction.meta.ip_address.ptr != copied.meta.ip_address.ptr);
    try std.testing.expectEqual(@as(usize, 1), copied.changes.items.len);
    try std.testing.expect(transaction.changes.items.ptr != copied.changes.items.ptr);
    try std.testing.expectEqual(RowChange.Action.insert, copied.changes.items[0].action);
    try std.testing.expectEqualStrings("public.addresses", copied.changes.items[0].table_name);
    try std.testing.expect(transaction.changes.items[0].table_name.ptr != copied.changes.items[0].table_name.ptr);
}
