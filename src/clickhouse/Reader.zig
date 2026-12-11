const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const Stream = @import("Stream.zig");
const Writer = @import("Writer.zig");

const Reader = @This();

buf: []u8,

stream: *Stream,

pub fn init(allocator: Allocator, stream: Stream) Reader {
    const static = try allocator.alloc(u8, 8192);

    return .{
        .stream = stream,
        .buf = static,
    };
}

pub const Error = Io.Reader;

pub fn readString(self: *Reader) Error![]u8 {
    const len = try self.readVarInt();

    return try self.take(len);
}

pub fn readVarInt(self: *Reader) Error!u64 {
    var result: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        const byte = try self.takeByte();
        const val = @as(u64, byte & 0x7F);
        result |= (val << shift);
        
        if ((byte & 0x80) == 0) break;
        shift += 7;
    }

    return result;
}

pub fn take(r: *Reader, n: usize) Error![]u8 {
    try r.stream.read(r.buf[0..n]);

    return r.buf[0..n];
}

pub fn takeByte(r: *Reader) Error!u8 {
    try r.stream.read(r.buf[0]);

    return r.buf[0];
}

pub inline fn takeInt(r: *Reader, comptime T: type, endian: std.builtin.Endian) Error!T {
    const n = @divExact(@typeInfo(T).int.bits, 8);
    return std.mem.readInt(T, try r.takeArray(n), endian);
}

pub fn takeArray(r: *Reader, comptime n: usize) Error!*[n]u8 {
    return (try r.take(n))[0..n];
}

test "readVarInt: ensure correct decoding" {
    const allocator = std.testing.allocator;

    const read_buffer = try allocator.alloc(u8, 512);
    defer allocator.free(read_buffer);

    var fixed_reader = Io.Reader.fixed(read_buffer);

    var reader = Reader.init(&fixed_reader);

    // zero
    const zero: u8 = 0;
    const zero_hex = "00";

    _ = try std.fmt.hexToBytes(read_buffer, zero_hex);

    const read_zero = try reader.readVarInt();
    try std.testing.expectEqual(zero, read_zero);
    fixed_reader.seek = 0;

    // one
    const one: u8 = 1;
    const one_hex = "01";

    _ = try std.fmt.hexToBytes(read_buffer, one_hex);

    const read_one = try reader.readVarInt();
    try std.testing.expectEqual(one, read_one);
    fixed_reader.seek = 0;

    // u8
    const unsigned8: u8 = 7;
    const unsigned8_hex = "07";

    _ = try std.fmt.hexToBytes(read_buffer, unsigned8_hex);

    const read_unsigned8 = try reader.readVarInt();
    try std.testing.expectEqual(unsigned8, read_unsigned8);
    fixed_reader.seek = 0;

    // u16
    const unsigned16: u16 = 24090;
    const unsigned16_hex = "9abc01";

    _ = try std.fmt.hexToBytes(read_buffer, unsigned16_hex);

    const read_unsigned16 = try reader.readVarInt();
    try std.testing.expectEqual(unsigned16, read_unsigned16);
    fixed_reader.seek = 0;

    // u32
    const unsigned32: u32 = 1475382682;
    const unsigned32_hex = "9a9bc2bf05";

    _ = try std.fmt.hexToBytes(read_buffer, unsigned32_hex);

    const read_unsigned32 = try reader.readVarInt();
    try std.testing.expectEqual(unsigned32, read_unsigned32);
    fixed_reader.seek = 0;

    // u64
    const unsigned64: u64 = 15596884590815070553;
    const unsigned64_hex = "d992afb2e4fcd0b9d801";

    _ = try std.fmt.hexToBytes(read_buffer, unsigned64_hex);

    const read_unsigned64 = try reader.readVarInt();
    try std.testing.expectEqual(unsigned64, read_unsigned64);
    fixed_reader.seek = 0;
}

test "readString: ensure correct decoding" {
    const allocator = std.testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var fixed_writer = Io.Writer.fixed(buffer);
    var writer = Writer.init(&fixed_writer);

    var fixed_reader = Io.Reader.fixed(buffer);
    var reader = Reader.init(&fixed_reader);

    // empty
    const empty_str = "";

    try writer.writeVarInt(empty_str.len);
    try writer.writeAll(empty_str);

    const read_empty_str = try reader.readString();
    try std.testing.expectEqualStrings(empty_str, read_empty_str);
    fixed_writer.end = 0;
    fixed_reader.seek = 0;

    // normal
    const normal_str = "this is a test";

    try writer.writeVarInt(normal_str.len);
    try writer.writeAll(normal_str);

    const read_normal_str = try reader.readString();
    try std.testing.expectEqualStrings(normal_str, read_normal_str);
    fixed_writer.end = 0;
    fixed_reader.seek = 0;
}

