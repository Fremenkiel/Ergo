const std = @import("std");
const Io = std.Io;

pub const Writer = @This();

writer: *Io.Writer,

pub fn init(writer: *Io.Writer) Writer {
    return .{
        .writer = writer,
    };
}

pub const Error = Io.Writer.Error;

pub fn writeString(w: *Writer, str: []const u8) Error!void {
    try w.writeVarInt(str.len);
    try w.writer.writeAll(str);
}

pub fn writeVarInt(w: *Writer, value: u64) Error!void {
    var v = value;
    while (true) {
        var byte: u8 = @truncate(v);
        byte &= 0x7F; // Keep 7 bits
        v >>= 7;
        
        if (v != 0) {
            byte |= 0x80; // Set continuation bit
            try w.writer.writeByte(byte);
        } else {
            try w.writer.writeByte(byte);
            break;
        }
    }
}

pub inline fn writeInt(w: *Writer, comptime T: type, value: T, endian: std.lang.Endian) Error!void {
    try w.writer.writeInt(value, endian);
}

pub fn writeAll(w: *Writer, bytes: []const u8) Error!void {
    try w.writer.writeAll(bytes);
}

pub fn writeByte(w: *Writer, byte: u8) Error!void {
    try w.writer.writeByte(byte);
}

pub fn flush(w: *Writer) Error!void {
    try w.writer.flush();
}
