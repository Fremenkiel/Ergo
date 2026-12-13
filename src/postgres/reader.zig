const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;

const assert = std.debug.assert;

const phantom = @import("phantom");

const packet = @import("packet.zig");
const Stream = @import("Stream.zig");
const types = @import("types.zig");

pub const Reader = @This(); 

pub const Message = struct {
    type: u8,
    data: []const u8,
    len: u32,
};

inner: *Io.Reader,

pub fn init(inner: *Io.Reader) @This() {
    return .{
        .inner = inner
    };
}

pub const Error = Stream.ReadWithTimeoutError;

pub fn read(r: *Reader) Error!Message {
    // type byte
    const message_type = try r.inner.takeByte();
    const message_length = mem.readInt(u32, r.inner.take(4), .big);
    const message = try r.inner.take(message_length);

    return .{
        .type = message_type,
        .data = message,
        .len = message_length,
    };

    // if (error_peek == false or message_type == 'E') {
    //     // how much extra data we already have
    //     const extra = pos - end;
    //     if (extra == 0) {
    //         // we have no more data in the buffer, reset everything to the start
    //         // so that we have the full buffer for future messages
    //         self.pos = 0;
    //         self.start = 0;
    //     } else {
    //         self.pos = pos;
    //         self.start = end;
    //     }
    // } else {
    //     self.pos = pos;
    // }

    // while (true) {
    //     if (message_length == 0) {
    //         // we don't yet know the length of this message
    //
    //         const start = self.start;
    //
    //         // how much of the next message we have
    //         const current_length = pos - start;
    //
    //         // we have enough data to figure the message length
    //         if (current_length > 4) {
    //             // + 1 for the type byte
    //             message_length = std.mem.readInt(u32, buf[start + 1 .. start + 5][0..4], .big) + 1;
    //
    //             if (message_length > buf.len) {
    //                 var new_buf: []u8 = undefined;
    //
    //                 if (buf.ptr == self.static.ptr) {
    //                     //currently using our static buffer, we need to allocate a larger one
    //                     new_buf = try self.allocator.alloc(u8, message_length);
    //                     @memcpy(new_buf[0..current_length], buf[start..pos]);
    //                 } else {
    //                     // currently using a dynamically allocated buffer, we'll
    //                     // grow or allocate a larger one (which is what realloc does)
    //                     new_buf = try self.allocator.realloc(buf, message_length);
    //                     if (start > 0) {
    //                         std.mem.copyForwards(u8, new_buf[0..current_length], new_buf[start..pos]);
    //                     }
    //                 }
    //
    //                 self.start = 0;
    //                 pos = current_length;
    //                 buf = new_buf;
    //                 self.buf = new_buf;
    //             } else if (message_length > buf.len - start) {
    //                 // our buffer is big enough, but not from where we're currently starting
    //                 std.mem.copyForwards(u8, buf[0..current_length], buf[start..pos]);
    //                 pos = current_length;
    //                 self.start = 0;
    //             }
    //         } else if (buf.len - start < 5) {
    //             // we don't even have enough space to read the 5 byte header
    //             std.mem.copyForwards(u8, buf[0..current_length], buf[start..pos]);
    //             pos = current_length;
    //             self.start = 0;
    //         }
    //     }
    //
    //     const n = try self.stream.readWithTimeout(buf[pos..], self.timeout_ms);
    //     if (n == 0) {
    //         return Error.Closed;
    //     }
    //     pos += n;
    //     if (self.buffered(pos, error_peek)) |msg| {
    //         return msg;
    //     }
    // }
}

// checks and consume if we already have a message buffered
// fn buffered(self: *@This(), pos: usize, error_peek: bool) ?Message {
//     const start = self.start;
//     const available = pos - start;
//
//     // we always need at least 5 bytes, 1 for the type and 4 for the length
//     if (available < 5) {
//         return null;
//     }
//     const buf = self.buf;
//
//     const len_end = start + 5;
//     const len = std.mem.readInt(u32, buf[start + 1 .. len_end][0..4], .big);
//
//     // +1 because the first byte, the message type, isn't included in the length
//     if (available < len + 1) {
//         return null;
//     }
//
//     // -4 because the len includes the 4 byte length header itself
//     const end = len_end + len - 4;
//
//     const message_type = buf[start];
//
//     if (error_peek == false or message_type == 'E') {
//         // how much extra data we already have
//         const extra = pos - end;
//         if (extra == 0) {
//             // we have no more data in the buffer, reset everything to the start
//             // so that we have the full buffer for future messages
//             self.pos = 0;
//             self.start = 0;
//         } else {
//             self.pos = pos;
//             self.start = end;
//         }
//     } else {
//         self.pos = pos;
//     }
//
//     return .{
//         .type = message_type,
//         .data = buf[len_end..end],
//         .len = len,
//     };
// }

const testing = std.testing;
const t = @import("t.zig");

test "Reader: next" {
    const allocator = testing.allocator;

    var buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    {
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 8, 0, 0, 0, 4 });
        const msg = try reader.read();
        try testing.expectEqual(8, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{}, msg.data);
    }

    {
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 1, 0, 0, 0, 5, 2 });

        const msg = try reader.read();
        try testing.expectEqual(1, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{2}, msg.data);
    }

    {
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 1, 0, 0, 0, 9, 1, 2, 3, 4, 19 });

        const msg = try reader.read();
        try testing.expectEqual(1, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 19 }, msg.data);
        // optimization, resets pos to 0 since we read an exact message
        try testing.expectEqual(0, reader.pos);
    }

    {
        // partial 2nd message, but closed without all the data
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 1, 0, 0, 0, 9, 1, 2, 3, 4, 19, 2 });

        const msg = try reader.read();
        try testing.expectEqual(1, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 19 }, msg.data);
        try testing.expectError(Reader.NextError.Closed, reader.next());
    }

    {
        // 2 full messages, 2nd message has no data
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 99, 0, 0, 0, 6, 200, 201, 2, 0, 0, 0, 4 });

        const msg1 = try reader.read();
        try testing.expectEqual(99, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 200, 201 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(2, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{}, msg2.data);
    }

    {
        // 2 full messages, 2nd message has data
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 99, 0, 0, 0, 6, 200, 201, 3, 0, 0, 0, 7, 1, 8, 2 });

        const msg1 = try reader.read();
        try testing.expectEqual(99, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 200, 201 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(3, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 1, 8, 2 }, msg2.data);
    }

    {
        // 2 full messages, split across packets
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 91, 0, 0, 0, 6, 200, 22, 4, 0, 0, 0, 5 });

        const msg1 = try reader.read();
        try testing.expectEqual(91, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 200, 22 }, msg1.data);

        try writer.writeAll(&[_]u8{73});
        const msg2 = try reader.read();
        try testing.expectEqual(4, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{73}, msg2.data);
    }

    {
        // not enough room in buffer for header of 2nd message
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 17, 0, 0, 0, 4, 5 });

        const msg1 = try reader.read();
        try testing.expectEqual(17, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{}, msg1.data);

        try writer.writeAll(&[_]u8{ 0, 0, 0, 6, 10, 12 });

        const msg2 = try reader.read();
        try testing.expectEqual(5, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 10, 12 }, msg2.data);
    }

    {
        // not enough room in buffer for header of 2nd message across multiple callss
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        try writer.writeAll(&[_]u8{ 17, 0, 0, 0, 5, 1, 200 });

        const msg1 = try reader.read();
        try testing.expectEqual(17, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{1}, msg1.data);

        try writer.writeAll(&[_]u8{ 0, 0 });
        try writer.writeAll(&[_]u8{0});
        try writer.writeAll(&[_]u8{ 7, 10, 12, 14 });

        const msg2 = try reader.read();
        try testing.expectEqual(200, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 10, 12, 14 }, msg2.data);
    }
}

// simulates message fragmentations
test "Reader: fuzz" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var r = t.getRandom(io);
    const random = r.random();

    const messages = [_]u8{ 1, 0, 0, 0, 4, 2, 0, 0, 0, 5, 1, 3, 0, 0, 0, 6, 1, 2, 4, 0, 0, 0, 24, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 5, 0, 0, 0, 8, 1, 2, 3, 4, 6, 0, 0, 0, 9, 1, 2, 3, 4, 5, 7, 0, 0, 0, 10, 1, 2, 3, 4, 5, 6, 8, 0, 0, 0, 11, 1, 2, 3, 4, 5, 6, 7, 9, 0, 0, 0, 25, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21 };

    for (0..400) |_| {
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        for (0..4) |_| {
            var buf: []const u8 = messages[0..];
            while (buf.len > 0) {
                const l = random.uintAtMost(usize, buf.len - 1) + 1;
                try writer.writeAll(buf[0..l]);
                buf = buf[l..];
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(1, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{}, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(2, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{1}, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(3, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{ 1, 2 }, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(4, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 }, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(5, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4 }, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(6, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5 }, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(7, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5, 6 }, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(8, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5, 6, 7 }, msg.data);
            }

            {
                const msg = try reader.read();
                try testing.expectEqual(9, msg.type);
                try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21 }, msg.data);
            }

            try testing.expectError(Error.ConnectionClosed, reader.read());
        }
    }
}

test "Reader: dynamic" {
    const allocator = testing.allocator;

    var buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    {
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        //  message bigger than static buffer
        try writer.writeAll(&[_]u8{ 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 });

        const msg = try reader.read();
        try testing.expectEqual(200, msg.type);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, msg.data);
    }

    {
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        //  2nd message bigger than static buffer
        try writer.writeAll(&[_]u8{ 199, 0, 0, 0, 6, 9, 8, 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 });

        const msg1 = try reader.read();
        try testing.expectEqual(199, msg1.type);
        try testing.expectEqualSlices(u8, &.{ 9, 8 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(200, msg2.type);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, msg2.data);
    }

    {
        var writer = Io.Writer.fixed(&buffer);
        var fixed_reader = Io.Reader.fixed(&buffer);

        var reader = Reader.init(&fixed_reader);

        // middle message bigger than static
        try writer.writeAll(&[_]u8{ 199, 0, 0, 0, 6, 9, 8, 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 198, 0, 0, 0, 5, 1 });

        const msg1 = try reader.read();
        try testing.expectEqual(199, msg1.type);
        try testing.expectEqualSlices(u8, &.{ 9, 8 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(200, msg2.type);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, msg2.data);

        const msg3 = try reader.read();
        try testing.expectEqual(198, msg3.type);
        try testing.expectEqualSlices(u8, &.{1}, msg3.data);
    }
}

test "Reader: read with timeout" {
    const allocator = testing.allocator;
    const io = testing.io;

    var buffer = try allocator.alloc(u8, 1);
    defer allocator.free(buffer);

    var database = try phantom.Phantom.init(allocator, io, "./test/template.db", "/tmp/ergo", .{
        .log_level = .{
            .fatal = .warn
        },
    });
    defer database.deinit();

    try database.spawn();

    const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ database.socket_path });
    defer allocator.free(socket);

    var stream = try Stream.init(allocator, io, socket, null, .off, .{ .timeout_ms = 250 });

    const socket_handle = stream.stream.socket.handle;
    defer Io.Threaded.closeFd(socket_handle);

    const pipes = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer {
        Io.Threaded.closeFd(pipes[0]);
        Io.Threaded.closeFd(pipes[1]);
    }

    stream.stream.socket.handle = pipes[0];

    var stream_reader = stream.reader(&buffer);
    var reader = Reader.init(&stream_reader);

    try testing.expectError(error.Timeout, reader.read());
}

// test "Reader: start/endFlow basic" {
//     const allocator = testing.allocator;
//
//     // 1st message is bigge than static
//     try s.writeAll(&[_]u8{ 1, 0, 0, 0, 8, 1, 2, 3, 4 });
//
//     // 2nd message is bigger than first
//     try s.writeAll(&[_]u8{ 2, 0, 0, 0, 10, 1, 2, 3, 4, 5, 6 });
//
//     // 3rd message is smaller than 2nd (should re-use previous buffer)
//     try s.writeAll(&[_]u8{ 3, 0, 0, 0, 9, 1, 2, 3, 4, 5 });
//
//     var reader = R.init(allocator, 5, &s) catch unreachable;
//     defer reader.deinit();
//
//     reader.startFlow(null);
//     const msg1 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, msg1.data);
//
//     const msg2 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, msg2.data);
//
//     const msg3 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, msg3.data);
//     reader.endFlow() catch unreachable;
// }
//
// test "Reader: start/endFlow overread into static" {
//     const allocator = testing.allocator;
//
//     const R = Reader(*t.Stream);
//     var s = try t.Stream.init(allocator, null);
//     defer s.deinit();
//
//     // 1st message is bigge than static
//     try s.writeAll(&[_]u8{ 1, 0, 0, 0, 8, 1, 2, 3, 4 });
//
//     // 2nd message is bigger than first
//     try s.writeAll(&[_]u8{ 2, 0, 0, 0, 10, 1, 2, 3, 4, 5, 6 });
//
//     // 3rd message is smaller than 2nd (should re-use previous buffer)
//     try s.writeAll(&[_]u8{ 3, 0, 0, 0, 9, 1, 2, 3, 4, 5 });
//
//     // 4th message is overread and fits in static
//     try s.writeAll(&[_]u8{ 3, 0, 0, 0, 5, 255 });
//
//     var reader = R.init(allocator, 7, &s) catch unreachable;
//     defer reader.deinit();
//
//     reader.startFlow(null);
//     const msg1 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, msg1.data);
//
//     const msg2 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, msg2.data);
//
//     const msg3 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, msg3.data);
//     reader.endFlow() catch unreachable;
//
//     const msg4 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{255}, msg4.data);
// }
//
// test "Reader: start/endFlow large overread" {
//     const allocator = testing.allocator;
//
//     const R = Reader(*t.Stream);
//     var s = try t.Stream.init(allocator, 8192);
//     defer s.deinit();
//
//     // 1st message is bigger than static
//     try s.writeAll(&[_]u8{ 1, 0, 0, 0, 8, 1, 2, 3, 4 });
//
//     // 2nd message is bigger than first
//     try s.writeAll(&[_]u8{ 2, 0, 0, 0, 18, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 });
//
//     // 3rd message is smaller than 2nd (should re-use previous buffer)
//     try s.writeAll(&[_]u8{ 3, 0, 0, 0, 9, 1, 2, 3, 4, 5 });
//
//     // 4rd message is huge
//     const bytes = @as([5000]u8, @splat('z'));
//     try s.writeAll([_]u8{ 4, 0, 0, 19, 140 } ++ &bytes);
//
//     // 5th message is overread and does not fit into static
//     try s.writeAll(&[_]u8{ 5, 0, 0, 0, 11, 255, 250, 245, 240, 235, 230, 225 });
//
//     var reader = R.init(allocator, 7, &s) catch unreachable;
//     defer reader.deinit();
//
//     reader.startFlow(null);
//     const msg1 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, msg1.data);
//
//     const msg2 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 }, msg2.data);
//
//     const msg3 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, msg3.data);
//
//     const msg4 = try reader.next();
//     try testing.expectEqualSlices(u8, &bytes, msg4.data);
//     reader.endFlow() catch unreachable;
//
//     const msg5 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 255, 250, 245, 240, 235, 230, 225 }, msg5.data);
// }
//
// test "Reader: start/endFlow large overread with flow-specific allocator" {
//     const allocator = testing.allocator;
//
//     const R = Reader(*t.Stream);
//     var s = try t.Stream.init(allocator, null);
//     defer s.deinit();
//
//     // 1st message is bigger than static
//     try s.writeAll(&[_]u8{ 1, 0, 0, 0, 8, 1, 2, 3, 4 });
//
//     // 2nd message is bigger than first
//     try s.writeAll(&[_]u8{ 2, 0, 0, 0, 10, 1, 2, 3, 4, 5, 6 });
//
//     // 3rd message is smaller than 2nd (should re-use previous buffer)
//     try s.writeAll(&[_]u8{ 3, 0, 0, 0, 9, 1, 2, 3, 4, 5 });
//
//     // 4th message is overread and does not fit into static
//     try s.writeAll(&[_]u8{ 3, 0, 0, 0, 11, 255, 250, 245, 240, 235, 230, 225 });
//
//     var reader = R.init(allocator, 7, &s) catch unreachable;
//     defer reader.deinit();
//
//     reader.startFlow(null);
//     const msg1 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, msg1.data);
//
//     const msg2 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, msg2.data);
//
//     const msg3 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, msg3.data);
//     reader.endFlow() catch unreachable;
//
//     const msg4 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 255, 250, 245, 240, 235, 230, 225 }, msg4.data);
// }
//
// test "Reader: startFlow with dynamic allocation into deinit " {
//     const allocator = testing.allocator;
//
//     const R = Reader(*t.Stream);
//     var s = try t.Stream.init(allocator, null);
//     defer s.deinit();
//
//     // 1st message is bigger than static
//     try s.writeAll(&[_]u8{ 1, 0, 0, 0, 8, 1, 2, 3, 4 });
//
//     var reader = R.init(allocator, 7, &s) catch unreachable;
//     defer reader.deinit();
//
//     reader.startFlow(null);
//     const msg1 = try reader.next();
//     try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, msg1.data);
// }
//
