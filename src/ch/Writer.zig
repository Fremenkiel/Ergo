const std = @import("std");
const Io = std.Io;

const Stream = @import("Stream.zig");

pub const Writer = @This();

stream: *Stream,

pub fn init(stream: *Stream) Writer {
    return .{
        .stream = stream,
    };
}

pub const Error = Io.Writer.Error;

pub fn writeString(w: *Writer, str: []const u8) Error!void {
    try w.writeVarInt(str.len);
    try w.writeAll(str);
}

pub fn writeVarInt(w: *Writer, value: u64) Error!void {
    var v = value;
    while (true) {
        var byte: u8 = @truncate(v);
        byte &= 0x7F; // Keep 7 bits
        v >>= 7;
        
        if (v != 0) {
            byte |= 0x80; // Set continuation bit
            try w.writeByte(byte);
        } else {
            try w.writeByte(byte);
            break;
        }
    }
}

pub inline fn writeInt(w: *Writer, comptime T: type, value: T, endian: std.lang.Endian) Error!void {
    var bytes: [@divExact(@typeInfo(T).int.bits, 8)]u8 = undefined;
    std.mem.writeInt(std.math.ByteAlignedInt(@TypeOf(value)), &bytes, value, endian);
    return w.writeAll(&bytes);
}

pub fn writeAll(w: *Writer, bytes: []const u8) Error!void {
    try w.stream.writeAll(bytes);
}

pub fn writeByte(w: *Writer, byte: u8) Error!void {
    try w.stream.writeAll(&.{byte});
}

pub fn flush(w: *Writer) Error!void {
    try w.stream.flush();
}

test "writeVarInt: ensure correct encoding" {
    const allocator = std.testing.allocator;

    const write_buffer = try allocator.alloc(u8, 512);
    defer allocator.free(write_buffer);

    var writer = Io.Writer.fixed(write_buffer);
    const w = &writer;

    // zero
    const zero: u8 = 0;
    const zero_hex = "00";

    const zero_bytes = try allocator.alloc(u8, zero_hex.len / 2);
    defer allocator.free(zero_bytes);
    _ = try std.fmt.hexToBytes(zero_bytes, zero_hex);

    try writeVarInt(w, zero);
    const zero_written_data = w.buffer[0..w.end];
    try std.testing.expectEqualStrings(zero_bytes, zero_written_data);
    w.end = 0;

    // one
    const one: u8 = 1;
    const one_hex = "01";

    const one_bytes = try allocator.alloc(u8, one_hex.len / 2);
    defer allocator.free(one_bytes);
    _ = try std.fmt.hexToBytes(one_bytes, one_hex);

    try writeVarInt(w, one);
    const one_written_data = w.buffer[0..w.end];
    try std.testing.expectEqualStrings(one_bytes, one_written_data);
    w.end = 0;
    
    // u8
    const unsigned8: u8 = 7;
    const unsigned8_hex = "07";

    const unsigned8_bytes = try allocator.alloc(u8, unsigned8_hex.len / 2);
    defer allocator.free(unsigned8_bytes);
    _ = try std.fmt.hexToBytes(unsigned8_bytes, unsigned8_hex);

    try writeVarInt(w, unsigned8);
    const unsigned8_written_data = w.buffer[0..w.end];
    try std.testing.expectEqualStrings(unsigned8_bytes, unsigned8_written_data);
    w.end = 0;

    // u16
    const unsigned16: u16 = 24090;
    const unsigned16_hex = "9abc01";

    const unsigned16_bytes = try allocator.alloc(u8, unsigned16_hex.len / 2);
    defer allocator.free(unsigned16_bytes);
    _ = try std.fmt.hexToBytes(unsigned16_bytes, unsigned16_hex);

    try writeVarInt(w, unsigned16);
    const unsigned16_written_data = w.buffer[0..w.end];
    try std.testing.expectEqualStrings(unsigned16_bytes, unsigned16_written_data);
    w.end = 0;

    // u32
    const unsigned32: u32 = 1475382682;
    const unsigned32_hex = "9a9bc2bf05";

    const unsigned32_bytes = try allocator.alloc(u8, unsigned32_hex.len / 2);
    defer allocator.free(unsigned32_bytes);
    _ = try std.fmt.hexToBytes(unsigned32_bytes, unsigned32_hex);

    try writeVarInt(w, unsigned32);
    const unsigned32_written_data = w.buffer[0..w.end];
    try std.testing.expectEqualStrings(unsigned32_bytes, unsigned32_written_data);
    w.end = 0;

    // u64
    const unsigned64: u64 = 15596884590815070553;
    const unsigned64_hex = "d992afb2e4fcd0b9d801";

    const unsigned64_bytes = try allocator.alloc(u8, unsigned64_hex.len / 2);
    defer allocator.free(unsigned64_bytes);
    _ = try std.fmt.hexToBytes(unsigned64_bytes, unsigned64_hex);

    try writeVarInt(w, unsigned64);
    const unsigned64_written_data = w.buffer[0..w.end];
    try std.testing.expectEqualStrings(unsigned64_bytes, unsigned64_written_data);
    w.end = 0;
}

test "writeString: ensure correct decoding" {
    const allocator = std.testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Io.Writer.fixed(buffer);
    const w = &writer;

    var reader = Io.Reader.fixed(buffer);
    const r = &reader;

    // empty
    const empty_str = "";

    try writeString(w, empty_str);

    const empty_len = try readVarInt(r);
    const empty_written_data = try r.take(empty_len);
    try std.testing.expectEqualStrings(empty_str, empty_written_data);
    w.end = 0;
    r.seek = 0;

    // normal
    const normal_str = "this is a test";

    try writeString(w, normal_str);

    const normal_len = try readVarInt(r);
    const normal_written_data = try r.take(normal_len);
    try std.testing.expectEqualStrings(normal_str, normal_written_data);
    w.end = 0;
    r.seek = 0;
}

