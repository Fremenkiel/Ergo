const std = @import("std");
const Io = std.Io;

const Stream = @import("Stream.zig");
const Reader = @import("Reader.zig");

pub const Writer = @This();

inner: *Io.Writer,

pub fn init(inner: *Io.Writer) Writer {
    return .{
        .inner = inner
    };
}

pub const Error = Stream.WriteAllError;

pub fn writeString(w: *Writer, str: []const u8) Error!void {
    try w.writeVarInt(str.len);
    try w.inner.writeAll(str);
}

pub fn writeVarInt(w: *Writer, value: u64) Error!void {
    return w.inner.writeLeb128(value);
}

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

test "writeVarInt: ensure correct encoding" {
    const allocator = std.testing.allocator;

    const write_buffer = try allocator.alloc(u8, 512);
    defer allocator.free(write_buffer);

    var fixed_writer = Io.Writer.fixed(write_buffer);
    var writer = Writer.init(&fixed_writer);

    // zero
    const zero: u8 = 0;
    const zero_hex = "00";

    const zero_bytes = try allocator.alloc(u8, zero_hex.len / 2);
    defer allocator.free(zero_bytes);
    _ = try std.fmt.hexToBytes(zero_bytes, zero_hex);

    try writer.writeVarInt(zero);
    const zero_written_data = write_buffer[0..fixed_writer.end];
    try std.testing.expectEqualStrings(zero_bytes, zero_written_data);
    fixed_writer.end = 0;

    // one
    const one: u8 = 1;
    const one_hex = "01";

    const one_bytes = try allocator.alloc(u8, one_hex.len / 2);
    defer allocator.free(one_bytes);
    _ = try std.fmt.hexToBytes(one_bytes, one_hex);

    try writer.writeVarInt(one);
    const one_written_data = write_buffer[0..fixed_writer.end];
    try std.testing.expectEqualStrings(one_bytes, one_written_data);
    fixed_writer.end = 0;
    
    // u8
    const unsigned8: u8 = 7;
    const unsigned8_hex = "07";

    const unsigned8_bytes = try allocator.alloc(u8, unsigned8_hex.len / 2);
    defer allocator.free(unsigned8_bytes);
    _ = try std.fmt.hexToBytes(unsigned8_bytes, unsigned8_hex);

    try writer.writeVarInt(unsigned8);
    const unsigned8_written_data = write_buffer[0..fixed_writer.end];
    try std.testing.expectEqualStrings(unsigned8_bytes, unsigned8_written_data);
    fixed_writer.end = 0;

    // u16
    const unsigned16: u16 = 24090;
    const unsigned16_hex = "9abc01";

    const unsigned16_bytes = try allocator.alloc(u8, unsigned16_hex.len / 2);
    defer allocator.free(unsigned16_bytes);
    _ = try std.fmt.hexToBytes(unsigned16_bytes, unsigned16_hex);

    try writer.writeVarInt(unsigned16);
    const unsigned16_written_data = write_buffer[0..fixed_writer.end];
    try std.testing.expectEqualStrings(unsigned16_bytes, unsigned16_written_data);
    fixed_writer.end = 0;

    // u32
    const unsigned32: u32 = 1475382682;
    const unsigned32_hex = "9a9bc2bf05";

    const unsigned32_bytes = try allocator.alloc(u8, unsigned32_hex.len / 2);
    defer allocator.free(unsigned32_bytes);
    _ = try std.fmt.hexToBytes(unsigned32_bytes, unsigned32_hex);

    try writer.writeVarInt(unsigned32);
    const unsigned32_written_data = write_buffer[0..fixed_writer.end];
    try std.testing.expectEqualStrings(unsigned32_bytes, unsigned32_written_data);
    fixed_writer.end = 0;

    // u64
    const unsigned64: u64 = 15596884590815070553;
    const unsigned64_hex = "d992afb2e4fcd0b9d801";

    const unsigned64_bytes = try allocator.alloc(u8, unsigned64_hex.len / 2);
    defer allocator.free(unsigned64_bytes);
    _ = try std.fmt.hexToBytes(unsigned64_bytes, unsigned64_hex);

    try writer.writeVarInt(unsigned64);
    const unsigned64_written_data = write_buffer[0..fixed_writer.end];
    try std.testing.expectEqualStrings(unsigned64_bytes, unsigned64_written_data);
    fixed_writer.end = 0;
}

test "writeString: ensure correct decoding" {
    const allocator = std.testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var fixed_writer = Io.Writer.fixed(buffer);
    var writer = Writer.init(&fixed_writer);

    var fixed_reader = Io.Reader.fixed(buffer);
    var reader = Reader.init(&fixed_reader);

    // empty
    const empty_str = "";

    try writer.writeString(empty_str);

    const empty_len = try reader.readVarInt();
    const empty_written_data = try reader.take(empty_len);
    try std.testing.expectEqualStrings(empty_str, empty_written_data);
    fixed_writer.end = 0;
    fixed_reader.seek = 0;

    // normal
    const normal_str = "this is a test";

    try writer.writeString(normal_str);

    const normal_len = try reader.readVarInt();
    const normal_written_data = try reader.take(normal_len);
    try std.testing.expectEqualStrings(normal_str, normal_written_data);
    fixed_writer.end = 0;
    fixed_reader.seek = 0;
}

