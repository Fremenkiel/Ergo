const std = @import("std");
const Io = std.Io;

const Reader = @This();

reader: *Io.Reader,

pub fn init(reader: *Io.Reader) Reader {
    return .{
        .reader = reader,
    };
}

pub const Error = Io.Reader;

pub fn readString(self: *Reader) Error![]u8 {
    const len = try self.readVarInt();

    return try self.reader.take(len);
}

pub fn readVarInt(self: *Reader) Error!u64 {
    var result: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        const byte = try self.reader.takeByte();
        const val = @as(u64, byte & 0x7F);
        result |= (val << shift);
        
        if ((byte & 0x80) == 0) break;
        shift += 7;
    }

    return result;
}

pub fn takeByte(r: *Reader) Error!u8 {
    return r.reader.takeByte();
}

pub inline fn takeInt(r: *Reader, comptime T: type, endian: std.builtin.Endian) Error!T {
    return r.reader.takeInt(type, endian);
}
