const std = @import("std");
const Io = std.Io;
const net = Io.net;
const HostName = net.HostName;
const UnixAddress = net.UnixAddress;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;

const assert = std.debug.assert;

const ssl = @import("ssl");
const TLS = ssl.TLS;
const SSL = ssl.SSL;

pub const Stream = @This();

pub const Config = struct {
    keepalive: bool = true,
    keepalive_idle: ?u32 = 30,
    keepalive_interval: ?u32 = 10,
    keepalive_count: ?u32 = 3,
};

io: Io,

stream: net.Stream,
buffer: []u8,
writer: *Io.Writer,

ssl_ctx: ?SSL,

pub const InitError = error{
SSLNotSupportedByServer,
};

pub fn init(allocator: Allocator, io: Io, host: []const u8, port: u16, tls: TLS, config: Config) InitError!Stream {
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

pub fn deinit(self: *Stream, allocator: Allocator) void {
    if (self.ssl) |*s| {
        s.deinit();
    }
    self.stream.close(self.io);
    allocator.free(self.buffer);
}

pub const WriteAllError = SSL.WriteError || Io.Writer.Error;

pub fn writeAll(self: *@This(), data: []const u8) WriteAllError!void {
    if (self.ssl) |*s| {
        return s.write(data);
    }

    try self.writer.writeAll(data);
}

pub const FlushError = Io.Writer.Error;

pub fn flush(self: *@This()) FlushError!void {
    if (!self.ssl) return;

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

pub const AttemptConnectionError = error{
UnixPathNotSupported,
} || UnixAddress.InitError || UnixAddress.ConnectError || HostName.ValidateError || HostName.ConnectError;

pub fn attemptConnection(io: Io, host: []const u8, port: u16) AttemptConnectionError!Io.net.Stream {
    if (isUnix(host)) {
        if (comptime net.has_unix_sockets == false or std.posix.AF == void) {
            return AttemptConnectionError.UnixPathNotSupported;
        }
        const addr: UnixAddress = try .init(host);
        return addr.connect(io);
    }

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

pub const SetKeepaliveError = posix.SetSockOptError;

fn setKeepalive(handle: posix.socket_t, opts: Config) SetKeepaliveError!void {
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
            try posix.setsockopt(handle, level, name, std.mem.asBytes(&v)) catch {};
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
