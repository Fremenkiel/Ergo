const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;
const testing = std.testing;

const assert = std.debug.assert;

const phantom = @import("phantom");

const packet = @import("packet.zig");
const Stream = @import("stream.zig").Stream;
const types = @import("types.zig");

pub const Writer = @This(); 

inner: *Io.Writer,

pub fn init(inner: *Io.Writer) Writer() {
    return .{
        .inner = inner
    };
}

pub const Error = Stream.WriteAllError;

pub inline fn writeInt(w: *Writer, comptime T: type, value: T, endian: std.lang.Endian) Error!void {
    return w.inner.writeInt(T, value, endian);
}

pub fn writeAll(w: *Writer, bytes: []const u8) Error!void {
    try w.inner.writeAll(bytes);
}

pub fn writeByte(w: *Writer, byte: u8) Error!void {
    try w.inner.writeAll(&.{byte});
}

pub fn flush(w: *Writer) Error!void {
    try w.inner.flush();
}

