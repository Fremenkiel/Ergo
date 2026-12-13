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
const Reader = @import("Reader.zig");
const Writer = @import("Writer.zig");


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

pub const Opts = struct {
    startup_parameters: ?std.hash_map.StringHashMap([]const u8),
};

allocator: mem.Allocator,
io: Io,

host: []const u8,
port: ?u16,
sslmode: TLS,
username: []const u8,
password: ?[]const u8,
database: []const u8,
application_name: []const u8,
slot: []const u8,
publication: []const u8,

opts: Opts,

last_lsn: u64 = 0,
last_timestamp: i64 = 0,

server_status: packet.ServerPacket,

parser: Parser,

err: ?Error,

// The underlying data for err
err_data: ?[]const u8,

stream: ?Stream,

read_buffer: [8192]u8 = undefined,
write_buffer: [8192]u8 = undefined,

reader: Reader = undefined,
writer: Writer = undefined,

// The current transation state, this is whatever the last ReadyForQuery
// message told us
state: State,

pub const InitError = Allocator.Error || ConnectError;

pub fn init(
    allocator: Allocator,
    io: Io,
    host: []const u8,
    port: ?u16,
    sslmode: TLS,
    username: []const u8,
    password: ?[]const u8,
    database: []const u8,
    application_name: []const u8,
    slot: []const u8,
    publication: []const u8,
    opts: Opts,
    ) InitError!*@This(){
    var self = try allocator.create(@This());
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .io = io,
        .host = host,
        .port = port,
        .sslmode = sslmode,
        .username = username,
        .password = password,
        .database = database,
        .application_name = application_name,
        .slot = slot,
        .publication = publication,
        .opts = opts,
        .server_status = .ReadyForQuery,
        .parser = .init(allocator),
        .err = null,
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

pub const StartFlowError = protocol.StartReplication.Error || EnsureStreamError;

pub fn startFlow(c: *Client) StartFlowError!void {
    try c.ensureStream();

    try protocol.StartReplication.write(&c.writer, c.slot, c.publication);
}

pub const EndFlowError = protocol.EndReplication.Error || EnsureStreamError;

pub fn endFlow(c: *Client) EndFlowError!void {
    try c.ensureStream();

    try protocol.EndReplication.write(&c.writer, c.slot);
}

pub const ReadWALError = error{
PostgresReplicationError,
TransactionErrorState,
TransactionStateUnknown,
} || Reader.ReadError || Parser.Error || Allocator.Error || Stream.WriteAllError || EnsureStreamError;

pub fn readWAL(c: *Client) !?Transaction {
    try c.ensureStream();

    var transaction: ?Transaction = null;

    while(true) {
        const msg = c.reader.read() catch |err| {
            switch (err) {
                Stream.ReadWithTimeoutError.ConnectionTimedOut => {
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

                                    try protocol.StandbyStatusUpdate.write(&c.writer, lsn, server_timestamp);

                                    return transaction.?;
                                }
                            } else {
                                if (start_lsn > c.last_lsn) {
                                    try protocol.StandbyStatusUpdate.write(&c.writer, start_lsn, server_timestamp);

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
                std.log.err("Error from server! Code: {s}, Message: {s}\n", .{pg_err.code, pg_err.message});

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

pub const SendCopyDoneError = protocol.CopyDone.WriteError;

pub fn sendCopyDone(c: *Client) SendCopyDoneError!void {
    try protocol.CopyDone.write(&c.stream);
}

pub const ConnectError = Stream.InitError || AuthError;

pub fn connect(c: *Client) ConnectError!void {
    c.stream = try Stream.init(c.allocator, c.io, .{
        .host = c.host,
        .port = c.port,
        .tls = c.sslmode,
    });
    errdefer c.stream.?.deinit(c.allocator);

    var stream_reader = c.stream.?.reader(&c.read_buffer);
    var stream_writer = c.stream.?.writer(&c.write_buffer);

    c.reader = .init(&stream_reader.interface);
    c.writer = .init(&stream_writer.interface);

    try c.auth();

    c.state = .idle;
}

pub const AuthError = error{
UnableToAuthenticate,
UnexpectedDBMessage,
} || SaslAuthError || Md5PasswordAuthError || PasswordAuthError || Reader.ReadError || protocol.AuthenticationRequest.ParseError || protocol.StartupMessage.WriteError || EnsureStreamError;

pub fn auth(c: *Client) AuthError!void {
    try c.ensureStream();

    // write our startup message
    try protocol.StartupMessage.write(c.allocator, &c.stream.?, .{
        .username = c.username,
        .database = c.database,
        .application_name = c.application_name,
        .startup_parameters = c.startup_parameters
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
        .password => try c.passwordAuth(c.password),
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
} || Reader.ReadError || SetErrError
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
    try protocol.SASLInitialResponse.write(&c.writer, sasl.client_first_message, "SCRAM-SHA-256");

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
    const client_final_message = try sasl.clientFinalMessage(c.password orelse "");
    defer c.allocator.free(client_final_message);
    try protocol.SASLResponse.write(&c.writer, client_final_message);

    // read the server final response
    const msg = try c.reader.next();
    switch (msg.type) {
        'R' => {},
        'E' => {
            return c.setErr(msg.data);
        },
        else => return SaslAuthError.InvalidSASLFlow,
    }
    const final_data = protocol.AuthenticationSASLFinal.parse(msg.data);
    try sasl.verifyServerFinal(final_data);
}

const Md5PasswordAuthError = PasswordAuthError || Allocator.Error || EnsureStreamError;

fn md5PasswordAuth(c: *Client, salt: []const u8) Md5PasswordAuthError!void {
    var hash: [16]u8 = undefined;

    var hasher = std.crypto.hash.Md5.init(.{});
    hasher.update(c.password orelse "");
    hasher.update(c.username);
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

    try protocol.PasswordMessage.write(&c.writer, password orelse "");
}

pub const ReadError = EnsureStreamError || Reader.Error;

pub fn read(c: *Client) ReadError!Reader.Message {
    try c.ensureStream();
    while (true) {
        const msg = c.reader.read() catch |err| {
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
