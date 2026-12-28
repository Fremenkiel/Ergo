const builtin = @import("builtin");

const std = @import("std");
const posix = std.posix;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const net = std.Io.net;
const HostName = Io.net.HostName;
const UnixAddress = net.UnixAddress;

const assert = std.debug.assert;

const phantom = @import("phantom");

const ssl = @import("ssl");
const TLS = ssl.TLS;
const SSL = ssl.SSL;
const SSL_CTX = ssl.SSL_CTX;

const protocol = @import("protocol.zig");

pub const Stream = @This();

pub const Config = struct {
    timeout_ms: i32 = 1_000,
    keepalive: bool = true,
    keepalive_idle: ?u32 = 30,
    keepalive_interval: ?u32 = 10,
    keepalive_count: ?u32 = 3,
};

allocator: Allocator,
io: Io,

timeout_ms: i32,

stream: Io.net.Stream,

ssl_ctx: ?SSL,

pub const InitError = error{
SSLNotSupportedByServer
} || AttemptConnectionError || KeepaliveError || WriteAllError || ReadError || SSL.InitError || Allocator.Error;

pub fn init(allocator: Allocator, io: Io, host: []const u8, port: ?u16, tls: TLS, config: Config) InitError!*Stream {
    const stream = try allocator.create(Stream);

    const io_stream = try attemptConnection(io, host, port);
    errdefer io_stream.close(io);

    const is_unix = isUnix(host);

    if (is_unix == false and config.keepalive == true) {
        try setKeepalive(io_stream.socket.handle, .{
            .keepalive_idle = config.keepalive_idle,
            .keepalive_interval = config.keepalive_interval,
            .keepalive_count = config.keepalive_count,
        });
    }

    stream.* = .{
        .allocator = allocator,
        .io = io,
        .ssl_ctx = null,
        .stream = io_stream,
        .timeout_ms = config.timeout_ms
    };

    if (is_unix == false and tls != .off)  {
        // PostgreSQL TLS starts off as a plain connection which we upgrade
        try stream.writeAll(&.{ 0, 0, 0, 8, 4, 210, 22, 47 });

        var buf = [1]u8{0};
        _ = try stream.read(&buf);

        if (buf[0] != 'S') {
            return InitError.SSLNotSupportedByServer;
        }

        stream.ssl_ctx = try SSL.init(
        allocator,
        host,
        tls,
        io_stream.socket.handle
    );
    }

    return stream;
}

pub fn deinit(s: *Stream) void {
    if (s.ssl_ctx) |*ssl_ctx| {
        ssl_ctx.deinit();
    }
    s.stream.close(s.io);

    s.allocator.destroy(s);
}

const ShutdownHow = enum { recv, send, both };

pub const ShutdownError = error{
SocketNotConnected,
SystemResources,
Unexpected,
};

pub fn shutdown(s: *const Stream, how: ShutdownHow) ShutdownError!void {
    const rc = posix.system.shutdown(s.stream.socket.handle, switch (how) {
        .recv => posix.system.SHUT.RD,
        .send => posix.system.SHUT.WR,
        .both => posix.system.SHUT.RDWR,
    });
    switch (posix.errno(rc)) {
        .SUCCESS => return,
        .BADF => unreachable,
        .INVAL => unreachable,
        .NOTCONN => return ShutdownError.SocketNotConnected,
        .NOTSOCK => unreachable,
        .NOBUFS => return ShutdownError.SystemResources,
        else => return ShutdownError.Unexpected,
    }
}

pub const WriteAllError = SSL.WriteError || Io.Writer.Error;

pub fn writeAll(s: *Stream, data: []const u8) WriteAllError!void {
    if (data.len == 0) return;

    if (s.ssl_ctx) |*ssl_ctx| {
        _ = try ssl_ctx.write(data);
        return;
    }

    var w = s.stream.writer(s.io, &.{});

    try w.interface.writeAll(data);
}

pub const ReadWithTimeoutError = ReadError;

// todo: redo with async select (kevin)
pub fn readWithTimeout(s: *Stream, buffer: []u8) ReadWithTimeoutError!usize {
    var fds = [_]std.posix.pollfd{
        .{ .fd = s.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 },
    };

    const ready_count = try posix.poll(&fds, s.timeout_ms);

    if (ready_count == 0) {
        return ReadWithTimeoutError.ConnectionTimedOut;
    }

    if ((fds[0].revents & posix.POLL.IN) != 0) {
        return s.read(buffer);
    }

    return ReadWithTimeoutError.Unexpected;
}

pub const ReadError = Io.Reader.Error || SSL.ReadError || net.Stream.Reader.Error;

pub fn read(self: *Stream, buf: []u8) ReadError!usize {
    if (buf.len == 0) return 0;

    const n = if (self.ssl_ctx) |*s|
        try s.read(buf)
    else blk: {
        var vecs: [1][]u8 = .{buf};
        break :blk try self.stream.read(self.io, &vecs);
    };

    if (n == 0) return ReadError.EndOfStream;

    return n;
}

pub const KeepaliveError = posix.SetSockOptError;

fn setKeepalive(handle: posix.socket_t, opts: Config) KeepaliveError!void {
    const on: c_int = 1;
    try posix.setsockopt(handle, posix.SOL.SOCKET, posix.SO.KEEPALIVE, std.mem.asBytes(&on));

    const TCP = posix.TCP;
    const level = posix.IPPROTO.TCP;

    if (opts.keepalive_idle) |idle| {
        const optname: ?u32 = comptime if (@hasDecl(TCP, "KEEPIDLE"))
            TCP.KEEPIDLE
        else if (@hasDecl(TCP, "KEEPALIVE"))
            TCP.KEEPALIVE
        else
            null;
        if (optname) |name| {
            const v: c_int = @intCast(idle);
            posix.setsockopt(handle, level, name, std.mem.asBytes(&v)) catch {};
        }
    }

    if (opts.keepalive_interval) |intvl| {
        if (comptime @hasDecl(TCP, "KEEPINTVL")) {
            const v: c_int = @intCast(intvl);
            posix.setsockopt(handle, level, TCP.KEEPINTVL, std.mem.asBytes(&v)) catch {};
        }
    }

    if (opts.keepalive_count) |cnt| {
        if (comptime @hasDecl(TCP, "KEEPCNT")) {
            const v: c_int = @intCast(cnt);
            posix.setsockopt(handle, level, TCP.KEEPCNT, std.mem.asBytes(&v)) catch {};
        }
    }
}

pub fn sendTerminate(s: *Stream, io: Io) void {
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    s.writeAll(&.{ 'X', 0, 0, 0, 4 }) catch {};
}

pub const AttemptConnectionError = error{
UnixPathNotSupported,
} || UnixAddress.InitError || UnixAddress.ConnectError || HostName.ValidateError || HostName.ConnectError;

pub fn attemptConnection(io: Io, host: []const u8, port: ?u16) AttemptConnectionError!Io.net.Stream {
    if (isUnix(host)) {
        if (comptime net.has_unix_sockets == false or std.posix.AF == void) {
            return AttemptConnectionError.UnixPathNotSupported;
        }
        const addr: UnixAddress = try .init(host);
        return addr.connect(io);
    }

    assert(port != null);

    const hostname: HostName = try .init(host);
    return hostname.connect(io, port.?, .{ .mode = .stream });
}

fn isUnix(host: []const u8) bool {
    if (host.len < 1) return false;
    if (host[0] == '/') return true;
    if (std.mem.startsWith(u8, host, "./")) return true;
    if (std.mem.startsWith(u8, host, "unix://")) return true;

    return false;
}

pub fn reader(s: *Stream, buf: []u8) Reader {
    return .{
        .stream = s,
        .interface = .{
            .vtable = &Reader.vtable,
            .buffer = buf,
            .seek = 0,
            .end = 0,
        },
    };
}
pub const Reader = struct {
    stream: *Stream,
    interface: Io.Reader,
    err: ?ReadError = null,

    const vtable: Io.Reader.VTable = .{
        .stream = streamFn,
    };

    fn streamFn(
        r: *Io.Reader,
        w: *Io.Writer,
        limit: Io.Limit,
    ) Io.Reader.StreamError!usize {
        if (limit == .nothing) return 0;

        const self: *Reader = @alignCast(
            @fieldParentPtr("interface", r),
        );

        const dest = limit.slice(
            try w.writableSliceGreedy(1),
        );

        const n = self.stream.readWithTimeout(dest) catch |err| switch (err) {
            ReadWithTimeoutError.EndOfStream => return Io.Reader.StreamError.EndOfStream,
            else => {
                self.err = err;
                return Io.Reader.StreamError.ReadFailed;
            },
        };

        if (n == 0) return Io.Reader.StreamError.EndOfStream;

        w.advance(n);

        return n;
    }
};

pub fn writer(s: *Stream, buf: []u8) Writer {
    return .{
        .stream = s,
        .interface = .{
            .vtable = &Writer.vtable,
            .buffer = buf,
            .end = 0,
        },
    };
}

pub const Writer = struct {
    stream: *Stream,
    interface: Io.Writer,
    err: ?WriteAllError = null,

    const vtable: Io.Writer.VTable = .{
        .drain = drain,
    };

    fn drain(
        w: *Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) Io.Writer.Error!usize {
        const self: *Writer = @alignCast(
            @fieldParentPtr("interface", w),
        );

        try self.writeAll(w.buffered());
        w.end = 0;

        var written: usize = 0;

        for (data[0 .. data.len - 1]) |bytes| {
            try self.writeAll(bytes);
            written += bytes.len;
        }

        const last = data[data.len - 1];

        for (0..splat) |_| {
            try self.writeAll(last);
            written += last.len;
        }

        return written;
    }

    fn writeAll(
        self: *Writer,
        bytes: []const u8,
    ) Io.Writer.Error!void {
        if (bytes.len == 0) return;

        self.stream.writeAll(bytes) catch |err| {
            self.err = err;
            return error.WriteFailed;
        };
    }
};

const testing = std.testing;

test "stream: connect to localhost" {
    const allocator = testing.allocator;
    const io = testing.io;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var template = try phantom.PostgresTcpTemplate.init(allocator, io, "./test/postgres/template.db", "/tmp/ergo");
    defer template.deinit();

    var instance = try template.spawn(.{
        .log_level = .err,
    });
    defer instance.deinit();

    var stream = try Stream.init(
    allocator,
    io,
    "localhost",
    instance.endpoint.port,
    .off,
    .{});
    defer stream.deinit();

    var stream_writer = stream.writer(buffer);

    try protocol.StartupMessage.write(
    &stream_writer.interface,
    "postgres",
    "db",
    "Ergo test",
    null
    );

    var read_buffer: [4096]u8 = undefined;
    _ = try stream.read(&read_buffer);

    try testing.expectEqual('R', read_buffer[0]);
}

test "stream: connect to socket" {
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

    var stream = try Stream.init(
    allocator,
    io,
    socket,
    null,
    .off,
    .{});
    defer stream.deinit();

    var stream_writer = stream.writer(buffer);

    try protocol.StartupMessage.write(
    &stream_writer.interface,
    "postgres",
    "db",
    "Ergo test",
    null 
    );

    var read_buffer: [4096]u8 = undefined;
    _ = try stream.read(&read_buffer);

    try testing.expectEqual('R', read_buffer[0]);
}

test "cancel stream while read" {
    const allocator = testing.allocator;
    const io = testing.io;

    var template = try phantom.PostgresUnixTemplate.init(allocator, io, "./test/postgres/template.db", "/tmp/ergo");
    defer template.deinit();

    var instance = try template.spawn(.{
        .log_level = .err
    });
    defer instance.deinit();

    const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ instance.endpoint.unix_path });
    defer allocator.free(socket);

    var stream = try Stream.init(
    allocator,
    io, 
    socket,
    null,
    .off,
    .{});
    defer allocator.destroy(stream);

    const socket_handle = stream.stream.socket.handle;
    defer Io.Threaded.closeFd(socket_handle);

    const pipes = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer {
        Io.Threaded.closeFd(pipes[0]);
        Io.Threaded.closeFd(pipes[1]);
    }

    stream.stream.socket.handle = pipes[0];

    var buf: [256]u8 = undefined;

    try testing.expectError(ReadWithTimeoutError.ConnectionTimedOut, stream.readWithTimeout(&buf));
}
