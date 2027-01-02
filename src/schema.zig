const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

pub const Column = struct {
    name: []const u8,
    is_key: bool,

    pub fn dupe(self: @This(), allocator: Allocator) Allocator.Error!@This() {
        return .{
            .name = try allocator.dupe(u8, self.name),
            .is_key = self.is_key,
        };
    }
};

pub const Table = struct {
    namespace: []const u8,
    name: []const u8,
    columns: ArrayList(Column),

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        for (self.columns.items) |*col| allocator.free(col.name);
        self.columns.clearAndFree(allocator);
        self.columns.deinit(allocator);

        allocator.free(self.namespace);
        allocator.free(self.name);
    }
};
