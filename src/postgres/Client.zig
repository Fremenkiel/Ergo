const std = @import("std");

const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const assert = std.debug.assert;

const ssl = @import("ssl");
const TLS = ssl.TLS;

const packet = @import("packet.zig");
const protocol = @import("protocol.zig");

const Error = @import("Error.zig");
const Parser = @import("Parser.zig");
const Stream = @import("Stream.zig");
const SASL = @import("Sasl.zig");
const Transaction = @import("../Transaction.zig");

const Reader = @import("reader.zig").Reader(Stream);

pub const Client = @This();

pub const State = enum {
    // booting
    init,

    // ready to use
    idle,

    // something bad happened
    fail,

    // we're doing a query
    query,

    // we're in a transaction
    transaction,
};

pub const Config = struct {
    host: []const u8,
    port: ?u16,
    sslmode: TLS = .off,
    timeout_ms: i32,

    username: []const u8,
    password: ?[]const u8,
    database: []const u8,
    application_name: []const u8,
    startup_parameters: ?std.hash_map.StringHashMap([]const u8),
};

allocator: mem.Allocator,
io: Io,

config: Config,

last_lsn: u64 = 0,
last_timestamp: i64 = 0,

server_status: packet.ServerPacket,

parser: Parser,

err: ?Error,

// The underlying data for err
err_data: ?[]const u8,

stream: ?Stream,

// The current transation state, this is whatever the last ReadyForQuery
// message told us
state: State,

reader: Reader,

pub const InitError = Allocator.Error || Stream.InitError || Reader.InitError;

pub fn init(allocator: mem.Allocator, io: Io, config: Config) InitError!*@This(){
    var self = try allocator.create(@This());
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .io = io,
        .config = config,
        .server_status = .ReadyForQuery,
        .parser = .init(allocator),
        .err = null,
        .reader = undefined,
        .stream = null,
        .err_data = null,
        .state = .init,
    };

    try self.connect();

    return self;
}

pub fn deinit(c: *Client) void {
    if (c.err_data) |err_data| {
        c.allocator.free(err_data);
    }
    c.reader.deinit();

    if (c.stream) |*s| {
        s.sendTerminate(c.io);
    }

    c.parser.deinit();

    c.allocator.destroy(c);
}

pub fn cancel(c: *Client) void {
    // todo: handle this (KSWA)
    if (c.stream == null) return;

    c.stream.?.shutdown(.recv) catch {};
}

pub const StartFlowError = Reader.StartWALFlowError || EnsureStreamError;

pub fn startFlow(c: *Client, wal: []const u8, timeout_ms: i32) StartFlowError!void {
    try c.ensureStream();

    try c.reader.startWALFlow(wal, timeout_ms);
}

pub const EndFlowError = Reader.EndWALFlowError || EnsureStreamError;

pub fn endFlow(c: *Client, wal: []const u8) EndFlowError!void {
    try c.ensureStream();

    try c.reader.endWALFlow(wal);
}

pub const ReadWALError = error{
PostgresReplicationError,
TransactionErrorState,
TransactionStateUnknown,
} || Reader.NextError || Parser.Error || Allocator.Error || SendStandbyStatusUpdateError || Io.Writer.Error || EnsureStreamError;

pub fn readWAL(c: *Client) !?Transaction {
    try c.ensureStream();

    var transaction: ?Transaction = null;

    while(true) {
        const msg = c.reader.next() catch |err| {
            switch (err) {
                error.Timeout => {
                    if (transaction == null) {
                        return err;
                    }
                    continue; 
                },
                else => return err,
            }
        };

        switch (msg.type) {
            'W' => {
                // Server entered COPY BOTH mode,
            },
            'd' => {
                if (msg.data.len == 0) continue;

                const data_type = msg.data[0];

                switch (data_type) {
                    'w' => {
                        assert(msg.data.len >= 25);

                        c.server_status = .XLogData;

                        if (transaction == null) transaction = .empty;

                        const start_lsn = mem.readInt(u64, msg.data[1..9][0..8], .big);
                        const server_timestamp = mem.readInt(i64, msg.data[17..25][0..8], .big);

                        c.last_timestamp = server_timestamp;

                        const payload = msg.data[25..];

                        const parse_response = try c.parser.parse(payload);

                        if (parse_response) |res| {
                            if (res.data) |row| {
                                try transaction.?.rows.append(c.allocator, row);
                            }

                            if (res.xid) |xid| {
                                transaction.?.meta.transaction_id = xid;
                            }

                            if (res.user_id) |user_id| {
                                transaction.?.meta.user_id = user_id;
                            }

                            if (res.ip_address) |ip_address| {
                                transaction.?.meta.ip_address = ip_address;
                            }

                            if (res.timestamp) |timestamp| {
                                transaction.?.meta.event_time = timestamp;
                            }

                            if (res.last_lsn) |lsn| {
                                if (lsn > c.last_lsn) {
                                    c.last_lsn = lsn;

                                    try c.sendStandbyStatusUpdate(lsn, server_timestamp);

                                    return transaction.?;
                                }
                            } else {
                                if (start_lsn > c.last_lsn) {
                                    try c.sendStandbyStatusUpdate(start_lsn, server_timestamp);

                                    c.last_lsn = start_lsn;
                                }
                            }
                        }
                    },
                    'k' => {
                        assert(msg.data.len >= 18);

                        c.server_status = .Keepalive;

                        const current_lsn = mem.readInt(u64, msg.data[1..9][0..8], .big);
                        const server_timestamp = mem.readInt(i64, msg.data[9..17][0..8], .big);
                        const reply_requested = msg.data[17];

                        if (current_lsn > c.last_lsn) {
                            c.last_lsn = current_lsn;
                        }
                        if (server_timestamp > c.last_timestamp) {
                            c.last_timestamp = server_timestamp;
                        }

                        if (reply_requested == 1) {
                            try c.conn.sendStandbyStatusUpdate(c.last_lsn, c.last_timestamp);
                        }
                    },
                    else => {}
                }
            },
            'E' => {
                const pg_err = Error.init(msg.data);
                std.log.debug("{s}", .{ pg_err.code});
                const err_msg = try c.allocator.print("Error from server! Code: {s}, Message: {s}\n", .{pg_err.code, pg_err.message});
                try std.Io.File.stderr().writeStreamingAll(c.io, err_msg);
                return ReadWALError.PostgresReplicationError;
            },
            'c' => {
                assert(msg.len == 4);

                c.server_status = .CopyDone;

                return null;
            },
            'C' => {
                c.server_status = .CommandComplete;

                return null;
            },
            'Z' => {
                c.server_status = .ReadyForQuery;

                const transaction_status = msg.data[0..1][0];

                switch (transaction_status) {
                    'I' => {
                        // Idle
                    },
                    'T' => {
                        // In Transaction
                    },
                    'E' => return ReadWALError.TransactionErrorState,
                    else => return ReadWALError.TransactionStateUnknown,
                }

                return null;
            },
            else => {
                // Ignore other messages
            }
        }
    }
}

pub const SendStandbyStatusUpdateError = WriteError;

pub fn sendStandbyStatusUpdate(c: *Client, last_lsn: u64, server_timestamp: i64) SendStandbyStatusUpdateError!void {
    var buf: [34]u8 = undefined;
    buf[0] = 'r';
    std.mem.writeInt(u64, buf[1..9], last_lsn, .big); // received
    std.mem.writeInt(u64, buf[9..17], last_lsn, .big); // flushed
    std.mem.writeInt(u64, buf[17..25], last_lsn, .big); // applied

    // Echo the server's timestamp to avoid needing OS clock functions
    std.mem.writeInt(i64, buf[25..33], server_timestamp, .big);
    buf[33] = 0; // reply requested

    var msg_lenbuf: [4]u8 = undefined;
    std.mem.writeInt(u32, &msg_lenbuf, 34 + 4, .big);
    try c.write("d");
    try c.write(&msg_lenbuf);
    try c.write(&buf);
}

pub const WriteError = Stream.WriteAllError;

pub fn write(c: *Client, data: []const u8) WriteError!void {
    try c.ensureStream();
    c.stream.?.writeAll(data) catch |err| {
        c.state = .fail;
        return err;
    };
}

pub const SendCopyDoneError = protocol.CopyDone.WriteError;

pub fn sendCopyDone(c: *Client) SendCopyDoneError!void {
    try protocol.CopyDone.write(&c.stream);
}

pub const ConnectError = InitError || AuthError;

pub fn connect(c: *Client) ConnectError!void {
    c.stream = try Stream.init(c.allocator, c.io, .{
        .host = c.config.host,
        .port = c.config.port,
        .tls = c.config.sslmode,
    });
    errdefer c.stream.deinit(c.allocator);

    c.reader = try Reader.init(c.allocator, c.stream);
    errdefer c.reader.deinit();

    try c.auth();

    c.state = .idle;
}

pub const AuthError = error{
UnableToAuthenticate,
UnexpectedDBMessage,
} || SaslAuthError || Md5PasswordAuthError || PasswordAuthError || Reader.NextError || protocol.AuthenticationRequest.ParseError || protocol.StartupMessage.WriteError || EnsureStreamError;

pub fn auth(c: *Client) AuthError!void {
    try c.ensureStream();
    c.reader.startFlow(c.config.timeout_ms);

    // ignore errors on endFlow, because it's troublesome to handle, and only
    // something really bad (like OOM) can happen, and that'll surface again
    // as soon as the app tries to use the connection.
    defer c.reader.endFlow() catch |err| {
        std.debug.print("Error: unable to end flow: {s}\n", .{@errorName(err)});
    };

    // write our startup message
    try protocol.StartupMessage.write(c.allocator, &c.stream.?, .{
        .username = c.config.username,
        .database = c.config.database,
        .application_name = c.config.application_name,
        .startup_parameters = c.config.startup_parameters
    });

    const init_msg = try c.reader.next();
    switch (init_msg.type) {
        'R' => {},
        'E' => {
            return c.setErr(init_msg.data);
        },
        else => return AuthError.UnexpectedDBMessage,
    }

    switch (try protocol.AuthenticationRequest.parse(init_msg.data)) {
        .ok => return,
        .sasl => |sasl| try c.saslAuth(sasl),
        .md5 => |salt| try c.md5PasswordAuth(salt),
        .password => try c.passwordAuth(c.config.password),
    }

    const final_msg = try c.reader.next();
    switch (final_msg.type) {
        'R' => {},
        'E' => {
            return c.setErr(final_msg.data);
        },
        else => return AuthError.UnexpectedDBMessage,
    }

    switch (try protocol.AuthenticationRequest.parse(final_msg.data)) {
        .ok => return,
        else => return AuthError.UnexpectedDBMessage,
    }

    while (true) {
        const msg = try c.read();
        switch (msg.type) {
            'Z' => {
                return;
            },
            'K' => {}, // TODO: BackendKeyData
            else => return c.unexpectedDBMessage(),
        }
    }
}

const SaslAuthError = error{
UnexpectedSha,
UnableToAuthenticate,
InvalidSASLFlow,
} || Reader.NextError || SetErrError
|| protocol.SASLInitialResponse.WriteError || protocol.AuthenticationSASLContinue.ParseError || protocol.SASLResponse.WriteError || protocol.AuthenticationSASLFinal.ParseError
|| SASL.Error || SASL.ServerResponseError || SASL.ClientFinalMessageError || SASL.VerifyServerFinalError || EnsureStreamError;

fn saslAuth(c: *Client, request: protocol.AuthenticationRequest.SASL) SaslAuthError!void {
    try c.ensureStream();
    if (!request.scram_sha_256) {
        return SaslAuthError.UnexpectedSha;
    }
    var sasl = try SASL.init(c.allocator, c.io);
    defer sasl.deinit();

    // send the client initial response
    try protocol.SASLInitialResponse.write(c.allocator, &c.stream.?, sasl.client_first_message, "SCRAM-SHA-256");

    // read the server continue response
    const init_msg = try c.reader.next();
    switch (init_msg.type) {
        'R' => {},
        'E' => {
            return c.setErr(init_msg.data);
        },
        else => return SaslAuthError.InvalidSASLFlow,
    }
    const continue_data = try protocol.AuthenticationSASLContinue.parse(init_msg.data);
    try sasl.serverResponse(continue_data);

    // send the client final response
    const client_final_message = try sasl.clientFinalMessage(c.config.password orelse "");
    defer c.allocator.free(client_final_message);
    try protocol.SASLResponse.write(c.allocator, &c.stream.?, client_final_message);

    // read the server final response
    const msg = try c.reader.next();
    switch (msg.type) {
        'R' => {},
        'E' => {
            return c.setErr(msg.data);
        },
        else => return SaslAuthError.InvalidSASLFlow,
    }
    const final_data = try protocol.AuthenticationSASLFinal.parse(msg.data);
    try sasl.verifyServerFinal(final_data);
}

const Md5PasswordAuthError = PasswordAuthError || Allocator.Error || EnsureStreamError;

fn md5PasswordAuth(c: *Client, salt: []const u8) Md5PasswordAuthError!void {
    var hash: [16]u8 = undefined;

    var hasher = std.crypto.hash.Md5.init(.{});
    hasher.update(c.config.password orelse "");
    hasher.update(c.config.username);
    hasher.final(&hash);

    const hex_hash = std.fmt.bytesToHex(&hash, .lower);
    var hex_hasher = std.crypto.hash.Md5.init(.{});
    hex_hasher.update(&hex_hash);
    hex_hasher.update(salt);
    hex_hasher.final(&hash);

    const password = try c.allocator.print("md5{s}", .{&std.fmt.bytesToHex(&hash, .lower)});

    try c.passwordAuth(password);
}

const PasswordAuthError = protocol.PasswordMessage.WriteError || EnsureStreamError;

fn passwordAuth(c: *Client, password: ?[]const u8) PasswordAuthError!void {
    try c.ensureStream();

    try protocol.PasswordMessage.write(c.allocator, &c.stream.?, password orelse "");
}

pub const ReadError = EnsureStreamError || Reader.Error;

pub fn read(c: *Client) ReadError!Reader.Message {
    try c.ensureStream();
    while (true) {
        const msg = c.reader.next() catch |err| {
            c.state = .fail;
            return err;
        };
        switch (msg.type) {
            'Z' => {
                c.state = switch (msg.data[0]) {
                    'I' => .idle,
                    'T' => .transaction,
                    'E' => .fail,
                    else => unreachable,
                };
                return msg;
            },
            'S' => {}, // TODO: ParameterStatus,
            'N' => {}, // TODO: NoticeResponse
            'E' => {
                return c.setErr(msg.data);
            },
            else => return msg,
        }
    }
}

pub const EnsureStreamError = ConnectError;

fn ensureStream(c: *Client) EnsureStreamError!void {
    if (c.stream == null) {
        try c.connect();
    }
}

pub const SetErrError = error{
PG
} || Allocator.Error;

fn setErr(c: *Client, data: []const u8) SetErrError {
    // That means clearing out any previous duped error data we had
    if (c.err_data) |err_data| {
        c.allocator.free(err_data);
    }

    const owned = try c.allocator.dupe(u8, data);
    c.err_data = owned;
    c.err = Error.init(owned);
    return SetErrError.PG;
}

pub const UnexpectedDBMessageError = error{ UnexpectedDBMessage };

pub fn unexpectedDBMessage(c: *Client) UnexpectedDBMessageError {
    c.state = .fail;
    return UnexpectedDBMessageError.UnexpectedDBMessage;
}

fn canQuery(c: *const Client) bool {
    if (c.state == .idle or c.state == .transaction) {
        return true;
    }

    return false;
}

pub fn readyForQuery(c: *Client) !void {
    const msg = try c.read();

    if (msg.type != 'Z') {
        return c.unexpectedDBMessage();
    }
}

pub const RecoverFromErrorError = error{ Canceled };
// Drain the trailing ReadyForQuery after a server error so the connection
// stays usable. Best-effort, but never swallow a cancellation.
pub fn recoverFromError(c: *Client) RecoverFromErrorError!void {
    c.readyForQuery() catch |err| {
        if (err == RecoverFromErrorError.Canceled) return RecoverFromErrorError.Canceled;
    };
}

test "PgClient: ensure read acknowledge" {
    // TODO: make this
}
