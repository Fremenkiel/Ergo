const std = @import("std");
const mem = std.mem;

const Allocator = mem.Allocator;

pub const ServerError = @This();

code: Code,
message: []const u8,
stack_trace: ?[]const u8,
nested: ?*ServerError,
allocator: Allocator,

pub const Error = Allocator.Error;

pub fn init(allocator: Allocator, code: Code, message: []const u8, stack_trace: ?[]const u8) Error!*ServerError {
    const err = try allocator.create(ServerError);

    err.* = .{
        .code = code,
        .message = try allocator.dupe(u8, message),
        .stack_trace = if (stack_trace) |trace| try allocator.dupe(u8, trace) else null,
        .nested = null,
        .allocator = allocator,
    };

    return err;
}

pub fn wrap(allocator: Allocator, code: Code, message: []const u8, nested: *ServerError) Error!*ServerError {
    const err = try allocator.create(ServerError);

    err.* = .{
        .code = code,
        .message = try allocator.dupe(u8, message),
        .stack_trace = null,
        .nested = nested,
        .allocator = allocator,
    };

    return err;
}

pub fn deinit(e: *ServerError) void {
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

pub fn log(e: ServerError) void {
    std.log.err("Server error ({s}): {s}", .{ @tagName(e.code), e.message });
    if (e.stack_trace) |st| {
        std.log.err("\nStack trace:\n{s}", .{st});
    }
    if (e.nested) |nested| {
        std.log.err("\nCaused by: ", .{});
        nested.log();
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
        const error_code: Code = @fromBackingInt(code);

        switch (error_code) {
            _ => return .Unknown,
            else => return error_code
        }
    }
};

