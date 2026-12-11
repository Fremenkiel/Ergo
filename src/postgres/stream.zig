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
const Phantom = phantom.Phantom;

const ssl = @import("ssl");
const TLS = ssl.TLS;
const SSL = ssl.SSL;
const SSL_CTX = ssl.SSL_CTX;

const Conn = @import("conn.zig").Conn;
const Reader = @import("reader.zig").Reader;
const StartupMessage = @import("protocol.zig").StartupMessage;


pub const Stream = struct {
    pub const Config = struct {
        keepalive: bool = true,
        keepalive_idle: ?u32 = 30,
        keepalive_interval: ?u32 = 10,
        keepalive_count: ?u32 = 3,
    };

    io: Io,

    stream: Io.net.Stream,
    buffer: []u8,
    writer: *Io.Writer,

    ssl: ?SSL,

    pub const InitError = error{
    SSLNotSupportedByServer
    } || AttemptConnectionError || KeepaliveError || Allocator.Error || WriteAllError || ReadError || SSL.InitError;

    pub fn init(allocator: Allocator, io: Io, host: []const u8, port: ?u16, tls: TLS, config: Config) InitError!Stream {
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

        const buffer = try allocator.alloc(u8, 1028);
        errdefer allocator.free(buffer);
        
        var writer = io_stream.writer(io, buffer);
        const w = &writer.interface; 

        var stream: Stream = .{
            .ssl = null,
            .stream = io_stream,
            .buffer = buffer,
            .writer = w,
            .io = io,
        };

        if (is_unix == false and tls != .off)  {
            // PostgreSQL TLS starts off as a plain connection which we upgrade
            try stream.writeAll(&.{ 0, 0, 0, 8, 4, 210, 22, 47 });
            var buf = [1]u8{0};
            _ = try stream.read(&buf);
            if (buf[0] != 'S') {
                return InitError.SSLNotSupportedByServer;
            }

            stream.ssl = try SSL.init(
                allocator,
                host,
                tls,
                io_stream.socket.handle
            );
        }

        return stream;
    }

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        if (self.ssl) |*s| {
            s.deinit();
        }
        self.stream.close(self.io);
        allocator.free(self.buffer);
    }

    pub fn shutdown(self: *const @This(), how: ShutdownHow) !void {
        return socketShutdown(self.stream.socket.handle, how);
    }

    pub const WriteAllError = SSL.WriteError || Io.Writer.Error;

    pub fn writeAll(self: *@This(), data: []const u8) WriteAllError!void {
        if (self.ssl) |*s| {
            return s.write(data);
        }

        try self.writer.writeAll(data);
        // todo: seperate flush (KSWA)
        try self.writer.flush();
    }

    pub const ReadError = SSL.ReadError || net.Stream.Reader.Error;

    pub fn read(self: *Stream, buf: []u8) ReadError!usize {
        if (self.ssl) |*s| {
            return s.read(buf);
        }

        var vecs: [1][]u8 = .{buf};
        const n = try self.stream.read(self.io, &vecs);

        if (n == 0 and buf.len != 0)
        return ReadError.EndOfStream;

        return n;
    }

    pub const ReadWithTimeoutError = error{
    Timeout,
    UnexpectedPollEvent,
    } || ReadError;

    // todo: redo with async select (kevin)
    pub fn readWithTimeout(self: *@This(), buffer: []u8, timeout_ms: i32) ReadWithTimeoutError!usize {
        var fds = [_]std.posix.pollfd{
            .{ .fd = self.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 },
        };

        const ready_count = try posix.poll(&fds, timeout_ms);

        if (ready_count == 0) {
            return ReadWithTimeoutError.Timeout;
        }

        if ((fds[0].revents & posix.POLL.IN) != 0) {
            return self.read(buffer);
        }

        return ReadWithTimeoutError.UnexpectedPollEvent;
    }
};

pub const KeepaliveError = posix.SetSockOptError;

fn setKeepalive(handle: posix.socket_t, opts: Stream.Config) KeepaliveError!void {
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

const ShutdownHow = enum { recv, send, both };

pub const SocketShutdownError = error{
SocketNotConnected,
SystemResources,
Unexpected,
};

fn socketShutdown(sock: posix.socket_t, how: ShutdownHow) SocketShutdownError!void {
    const rc = posix.system.shutdown(sock, switch (how) {
        .recv => posix.system.SHUT.RD,
        .send => posix.system.SHUT.WR,
        .both => posix.system.SHUT.RDWR,
    });
    switch (posix.errno(rc)) {
        .SUCCESS => return,
        .BADF => unreachable,
        .INVAL => unreachable,
        .NOTCONN => return SocketShutdownError.SocketNotConnected,
        .NOTSOCK => unreachable,
        .NOBUFS => return SocketShutdownError.SystemResources,
        else => return SocketShutdownError.Unexpected,
    }
}

pub fn sendTerminate(stream: *Stream, io: Io) void {
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    stream.writeAll(&.{ 'X', 0, 0, 0, 4 }) catch {};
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

const testing = std.testing;

test "stream: connect to localhost" {
    const allocator = testing.allocator;
    const io = testing.io;

    var stream = try Stream.init(allocator, io, .{
        .host = "localhost",
        .port = 5432,
        .tls = .off,
    });
    defer stream.deinit(allocator);

    var buf: [4096]u8 = undefined;

    try StartupMessage.write(allocator, &stream, .{
        .username = "postgres",
        .database = "db",
        .application_name = "Ergo test",
        .startup_parameters = null 
    });

    _ = try stream.read(&buf);

    try testing.expectEqual('R', buf[0]);
}

test "stream: connect to socket" {
    const allocator = testing.allocator;
    const io = testing.io;

    var database = try phantom.Phantom.init(allocator, io, "./test/template.db", "/tmp/ergo", .{
        .log_level = .{
            .fatal = .warn,
        },
    });
    defer database.deinit();

    try database.spawn();

    const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ database.socket_path });
    defer allocator.free(socket);

    var stream = try Stream.init(allocator, io, .{
        .host = socket,
        .port = null,
        .tls = .off
    });
    defer stream.deinit(allocator);

    var buf: [4096]u8 = undefined;

    try StartupMessage.write(allocator, &stream, .{
        .username = "postgres",
        .database = "db",
        .application_name = "Ergo test",
        .startup_parameters = null 
    });

    _ = try stream.read(&buf);

    try testing.expectEqual('R', buf[0]);
}

test "cancel stream while read" {
    const allocator = testing.allocator;
    const io = testing.io;

    var database = try phantom.Phantom.init(allocator, io, "./test/template.db", "/tmp/ergo", .{
        .log_level = .{
            .fatal = .warn
        },
    });
    defer database.deinit();

    try database.spawn();

    const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ database.socket_path });
    defer allocator.free(socket);

    var stream = try Stream.init(allocator, io, .{ 
        .host = socket,
        .port = null,
        .tls = .off
    });
    defer allocator.free(stream.buffer);

    const socket_handle = stream.stream.socket.handle;
    defer Io.Threaded.closeFd(socket_handle);

    const pipes = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer {
        Io.Threaded.closeFd(pipes[0]);
        Io.Threaded.closeFd(pipes[1]);
    }

    stream.stream.socket.handle = pipes[0];

    var buf: [256]u8 = undefined;

    try testing.expectError(error.Timeout, stream.readWithTimeout(&buf, 250));
}
