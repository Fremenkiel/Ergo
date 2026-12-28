const builtin = @import("builtin");
const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const net = std.Io.net;

const Io = std.Io;
const Allocator = mem.Allocator;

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

    if (payload_length == 0)
    return .{
        .type = message_type,
        .data = &.{}
    };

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
            const remaining_len = self.remaining.len;
            try w.writeAll(self.remaining);
            self.remaining = &.{};
            return remaining_len;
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

test "Reader: read empty body" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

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
    try testing.expectError(Error.EndOfStream, reader.read());
}

test "Reader: read one byte body" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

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
    try testing.expectError(Error.EndOfStream, reader.read());
}

test "Reader: read simple body" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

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
    try testing.expectError(Error.EndOfStream, reader.read());
}

test "Reader: read partial data ensure end of stream" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);
    const input = [_]u8{ 1, 0, 0, 0, 9, 1, 2, 3, 4, 19, 2 };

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
    try testing.expectError(Error.EndOfStream, reader.read());
}

test "Reader: read two messages no body" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);
    const input = [_]u8{ 99, 0, 0, 0, 6, 200, 201, 2, 0, 0, 0, 4 };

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

    try testing.expectError(Error.EndOfStream, reader.read());
}

test "Reader: read two messages with data" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);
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

    try testing.expectError(Error.EndOfStream, reader.read());
}

test "Reader: read two messages split across packets" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);
    const packet_1 = [_]u8{ 91, 0, 0, 0, 6, 200, 22, 4, 0, 0, 0, 5 };
    const packet_2 = [_]u8{73};

    const input = packet_1 ++ packet_2;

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

    try testing.expectError(Error.EndOfStream, reader.read());
}

test "Reader: read two message buffer restriction" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);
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

    try testing.expectError(Error.EndOfStream, reader.read());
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
        10,
        );

        var reader = Reader.init(
        allocator,
        &source.interface,
        .{});

        const msg = try reader.read();
        try testing.expectEqual(200, msg.type);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, msg.data);

        try testing.expectError(Error.EndOfStream, reader.read());
    }

    {
        //  2nd message bigger than static buffer
        const input = [_]u8{ 199, 0, 0, 0, 6, 9, 8, 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };

        var source = Source.init(
        buffer,
        &input,
        10,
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

        try testing.expectError(Error.EndOfStream, reader.read());
    }

    {
        // middle message bigger than static
        const input = [_]u8{ 199, 0, 0, 0, 6, 9, 8, 200, 0, 0, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 198, 0, 0, 0, 5, 1 };

        var source = Source.init(
        buffer,
        &input,
        10,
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

        try testing.expectError(Error.EndOfStream, reader.read());
    }
}

test "Reader: read with timeout" {
    const allocator = testing.allocator;
    const io = testing.io;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var template = try phantom.PostgresUnixTemplate.init(allocator, io, "./test/postgres/template.db", "/tmp/ergo");
    defer template.deinit();

    var instance = try template.spawn(.{
        .log_level = .err
    });
    defer instance.deinit();

    const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ instance.endpoint.unix_path });
    defer allocator.free(socket);

    var stream = try Stream.init(allocator, io, socket, null, .off, .{ .timeout_ms = 250 });
    defer allocator.destroy(stream);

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

    try testing.expectError(Io.Reader.StreamError.ReadFailed, reader.read());
    try testing.expectEqual(Stream.ReadError.ConnectionTimedOut, stream_reader.err.?);
}
