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
};

pub const Opts = struct {
    max_payload_size: usize = 64 * 1024 * 1024,
};

allocator: Allocator,

inner: *Io.Reader,

max_payload_size: usize,

payload_buffer: []u8 = &.{},

pub fn init(
allocator: Allocator,
inner: *Io.Reader,
opts: Opts
) @This() {
    return .{
        .inner = inner,
        .allocator = allocator,
        .max_payload_size = opts.max_payload_size
    };
}

pub fn deinit(r: *Reader) void {
    if (r.payload_buffer.len != 0) {
        r.allocator.free(r.payload_buffer);
    }
    r.payload_buffer = &.{};
}

pub const Error = error{
InvalidMessageLength,
MessageTooLarge,
} || Stream.ReadWithTimeoutError || PayloadBufferError;

pub fn read(r: *Reader) Error!Message {
    const message_type = try r.inner.takeByte();
    const wire_length = try r.inner.takeInt(u32, .big);

    if (wire_length < 4) return Error.InvalidMessageLength;

    const payload_length = wire_length - 4;
    if (payload_length > r.max_payload_size)
    return Error.MessageTooLarge;

    const payload = if (payload_length <= r.inner.buffer.len)
        try r.inner.take(payload_length)
        else blk: {
            const dest = try r.ensurePayloadCapacity(payload_length);
            try r.inner.readSliceAll(dest);
            break :blk dest;
        };

    return .{
        .type = message_type,
        .data = payload,
    };
}

const PayloadBufferError = error{
MessageTooLarge,
} || Allocator.Error;

fn ensurePayloadCapacity(
r: *Reader,
needed: usize,
   ) PayloadBufferError![]u8 {
    if (needed > r.max_payload_size) {
        return error.MessageTooLarge;
    }

    if (needed > r.payload_buffer.len) {
        const new_buffer = try r.allocator.alloc(u8, needed);

        if (r.payload_buffer.len != 0) {
            r.allocator.free(r.payload_buffer);
        }

        r.payload_buffer = new_buffer;
    }

    return r.payload_buffer[0..needed];
}

const testing = std.testing;
const t = @import("t.zig");

const Source = struct {
    interface: Io.Reader,
    remaining: []const u8,
    max_chunk: usize,
    reads: usize = 0,

    fn init(
    storage: []u8,
    input: []const u8,
    max_chunk: usize,
    ) Source {
        return .{
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = storage,
                .seek = 0,
                .end = 0,
            },
            .remaining = input,
            .max_chunk = max_chunk,
        };
    }

    fn stream(
    r: *Io.Reader,
    w: *Io.Writer,
    limit: Io.Limit,
    ) Io.Reader.StreamError!usize {
        if (limit == .nothing) return 0;

        const self: *Source = @alignCast(
        @fieldParentPtr("interface", r),
        );

        // EOF means the entire source is exhausted,
        // not merely that one fragment has ended.
        if (self.remaining.len == 0) return error.EndOfStream;

        if (self.max_chunk == 0) {
            try w.writeAll(self.remaining);
            self.remaining = &.{};
            return self.remaining.len;
        }

        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = @min(
        dest.len,
        self.max_chunk,
        self.remaining.len,
        );

        @memcpy(dest[0..n], self.remaining[0..n]);
        self.remaining = self.remaining[n..];
        self.reads += 1;
        w.advance(n);

        return n;
    }
};

test "Reader: next" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    {
        const input = [_]u8{ 8, 0, 0, 0, 4 };

        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg = try reader.read();
        try testing.expectEqual(8, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{}, msg.data);
    }

    {
        const input = [_]u8{ 1, 0, 0, 0, 5, 2 };

        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg = try reader.read();
        try testing.expectEqual(1, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{2}, msg.data);
    }

    {
        const input = [_]u8{ 1, 0, 0, 0, 9, 1, 2, 3, 4, 19 };

        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg = try reader.read();
        try testing.expectEqual(1, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 19 }, msg.data);
    }

    {
        const input = [_]u8{ 1, 0, 0, 0, 9, 1, 2, 3, 4, 19, 2 };

        // partial 2nd message, but closed without all the data
        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg = try reader.read();
        try testing.expectEqual(1, msg.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 19 }, msg.data);
        try testing.expectError(Reader.Error.EndOfStream, reader.read());
    }

    {
        const input = [_]u8{ 99, 0, 0, 0, 6, 200, 201, 2, 0, 0, 0, 4 };

        // 2 full messages, 2nd message has no data
        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg1 = try reader.read();
        try testing.expectEqual(99, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 200, 201 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(2, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{}, msg2.data);
    }

    {
        const input = [_]u8{ 99, 0, 0, 0, 6, 200, 201, 3, 0, 0, 0, 7, 1, 8, 2 };

        // 2 full messages, 2nd message has data
        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg1 = try reader.read();
        try testing.expectEqual(99, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 200, 201 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(3, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 1, 8, 2 }, msg2.data);
    }

    {
        const packet_1 = [_]u8{ 91, 0, 0, 0, 6, 200, 22, 4, 0, 0, 0, 5 };
        const packet_2 = [_]u8{73};

        const input = packet_1 ++ packet_2;

        // 2 full messages, split across packets
        var source = Source.init(
        buffer,
        &input,
        packet_1.len,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg1 = try reader.read();
        try testing.expectEqual(91, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 200, 22 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(4, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{73}, msg2.data);
    }

    {
        // not enough room in buffer for header of 2nd message
        const packet_1 = [_]u8{ 17, 0, 0, 0, 4, 5 };
        const packet_2 = [_]u8{ 0, 0, 0, 6, 10, 12 };

        const input = packet_1 ++ packet_2;

        // 2 full messages, split across packets
        var source = Source.init(
        buffer,
        &input,
        packet_1.len,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg1 = try reader.read();
        try testing.expectEqual(17, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{}, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(5, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 10, 12 }, msg2.data);
    }

    {
        // not enough room in buffer for header of 2nd message across multiple callss
        const packet_1 = [_]u8{ 17, 0, 0, 0, 5, 1, 200 };
        const packet_2 = [_]u8{ 0, 0, 0, 7, 10, 12, 14 };

        const input = packet_1 ++ packet_2;

        // 2 full messages, split across packets
        var source = Source.init(
        buffer,
        &input,
        packet_1.len,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg1 = try reader.read();
        try testing.expectEqual(17, msg1.type);
        try testing.expectEqualSlices(u8, &[_]u8{1}, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(200, msg2.type);
        try testing.expectEqualSlices(u8, &[_]u8{ 10, 12, 14 }, msg2.data);
    }
}

test "Reader: fragmented input" {
    const allocator = testing.allocator;

    const input = [_]u8{
        // Type 1, empty payload.
        1, 0, 0, 0, 4,

        // Type 2, three-byte payload.
        2, 0, 0, 0, 7, 0xAA, 0xBB, 0xCC,

        // Type 3, two-byte payload.
        3, 0, 0, 0, 6, 0xDD, 0xEE,
    };

    for (1..9) |chunk_size| {
        var storage: [8]u8 = undefined;

        var source = Source.init(
        &storage,
        &input,
        chunk_size,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const first = try reader.read();
        try testing.expectEqual(@as(u8, 1), first.type);
        try testing.expectEqualSlices(u8, &.{}, first.data);

        const second = try reader.read();
        try testing.expectEqual(@as(u8, 2), second.type);
        try testing.expectEqualSlices(
        u8,
        &.{ 0xAA, 0xBB, 0xCC },
        second.data,
    );

        const third = try reader.read();
        try testing.expectEqual(@as(u8, 3), third.type);
        try testing.expectEqualSlices(
        u8,
        &.{ 0xDD, 0xEE },
        third.data,
        );

        try testing.expectError(
        error.EndOfStream,
        reader.read(),
        );

        try testing.expect(source.reads > 1);
    }
}

test "Reader: dynamic" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 10);
    defer allocator.free(buffer);

    {
        //  message bigger than static buffer
        const input = [_]u8{ 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };

        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg = try reader.read();
        try testing.expectEqual(200, msg.type);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, msg.data);
    }

    {
        //  2nd message bigger than static buffer
        const input = [_]u8{ 199, 0, 0, 0, 6, 9, 8, 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };

        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg1 = try reader.read();
        try testing.expectEqual(199, msg1.type);
        try testing.expectEqualSlices(u8, &.{ 9, 8 }, msg1.data);

        const msg2 = try reader.read();
        try testing.expectEqual(200, msg2.type);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, msg2.data);
    }

    {
        // middle message bigger than static
        const input = [_]u8{ 199, 0, 0, 0, 6, 9, 8, 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 198, 0, 0, 0, 5, 1 };

        var source = Source.init(
        buffer,
        &input,
        0,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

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

    const buffer = try allocator.alloc(u8, 512);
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

    var stream_reader = stream.reader(buffer);
    var reader = Reader.init(
    allocator,
    &stream_reader.interface,
    .{}
    );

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
