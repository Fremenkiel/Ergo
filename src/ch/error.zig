const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Error = @This();

code: Code,
message: []const u8,
stack_trace: ?[]const u8,
nested: ?*Error,
allocator: Allocator,

pub const InitError = Allocator.Error;

pub fn init(allocator: Allocator, code: Code, message: []const u8) InitError!*Error {
    const err = try allocator.create(Error);

    err.* = .{
        .code = code,
        .message = try allocator.dupe(u8, message),
        .stack_trace = null,
        .nested = null,
        .allocator = allocator,
    };

    return err;
}

pub const InitWithStackError = Allocator.Error;

pub fn initWithStack(allocator: Allocator, code: Code, message: []const u8, stack_trace: []const u8) InitWithStackError!*Error {
    const err = try allocator.create(Error);

    err.* = .{
        .code = code,
        .message = try allocator.dupe(u8, message),
        .stack_trace = try allocator.dupe(u8, stack_trace),
        .nested = null,
        .allocator = allocator,
    };
    return err;

}

pub const WrapError = Allocator.Error;

pub fn wrap(allocator: Allocator, code: Code, message: []const u8, nested: *Error) WrapError!*Error {
    const err = try allocator.create(Error);

    err.* = .{
        .code = code,
        .message = try allocator.dupe(u8, message),
        .stack_trace = null,
        .nested = nested,
        .allocator = allocator,
    };

    return err;
}

pub fn deinit(e: *Error) void {
    e.allocator.free(e.message);
    if (e.stack_trace) |st| {
        e.allocator.free(st);
    }
    if (e.nested) |nested| {
        nested.deinit();
        e.allocator.destroy(nested);
    }
    e.allocator.destroy(e);
}

pub fn format(e: Error, comptime fmt: []const u8, options: std.fmt.FormatOptions, writer: anytype) !void {
    try writer.print("{s}: {s}", .{ @tagName(e.code), e.message });
    if (e.stack_trace) |st| {
        try writer.print("\nStack trace:\n{s}", .{st});
    }
    if (e.nested) |nested| {
        try writer.print("\nCaused by: ", .{});
        try nested.format(fmt, options, writer);
    }
}

pub const Code = enum(u32) {
    Unknown = 0,
    NetworkError = 1,
    BadResponse = 2,
    ParseError = 3,
    TypeMismatch = 4,
    Timeout = 5,
    Cancelled = 6,
    ServerError = 7,
    ProtocolError = 8,
    CompressionError = 9,
    _,
    
    pub fn fromInt(code: u32) Code {
        const error_code: Code = @enumFromInt(code);

        switch (error_code) {
            _ => return .Unknown,
            else => return error_code
        }
    }
};

