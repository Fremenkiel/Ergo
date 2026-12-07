const std = @import("std");

const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const assert = std.debug.assert;

const ssl = @import("ssl");
const TLS = ssl.TLS;

const pg = @import("pg");
const t = @import("t.zig");
const types = @import("types");

pub const PgClientError = error{
PostgresReplicationError,
UnableToSendCopyDone,
TransactionErrorState,
TransactionStateUnknown,
};

pub const PgClient = struct {
    pub const Config = struct {
        host: []const u8,
        port: ?u16,
        sslmode: TLS = .off,
        username: []const u8,
        password: ?[]const u8,
        database: []const u8,
        timeout_ms: i32 = 500,
        application_name: []const u8,
    };

    allocator: mem.Allocator,
    io: Io,

    config: Config,

    last_lsn: u64 = 0,
    last_timestamp: i64 = 0,

    server_status: pg.ServerPacket,

    parser: pg.Parser,

    conn: *pg.Conn,

    pub const InitError = Allocator.Error || ConnectError;

    pub fn init(allocator: mem.Allocator, io: Io, conf: Config) InitError!*@This(){
        var self = try allocator.create(@This());
        self.* = .{
            .allocator = allocator,
            .io = io,
            .config = conf,
            .server_status = .ReadyForQuery,
            .parser = .init(allocator),
            .conn = undefined,
        };
        errdefer allocator.destroy(self);

        try self.connect();
        errdefer self.deinit();

        return self;
    }

    pub fn deinit(self: *@This()) void {
        self.conn.deinit();
        self.allocator.destroy(self.conn);
        self.parser.deinit();

        self.allocator.destroy(self);
    }

    pub fn cancel(self: *@This()) void {
        self.conn.cancel();
    }

    pub const StartFlowError = pg.Reader.StartWALFlowError;

    pub fn startFlow(self: *@This(), wal: []const u8, timeout_ms: i32) StartFlowError!void {
        try self.conn.reader.startWALFlow(wal, timeout_ms);
    }

    pub const EndFlowError = pg.Reader.EndWALFlowError;

    pub fn endFlow(self: *@This(), wal: []const u8) EndFlowError!void {
        try self.conn.reader.endWALFlow(wal);
    }

    pub const ReadWALError = error{
    PostgresReplicationError,
    TransactionErrorState,
    TransactionStateUnknown,
    } || pg.Reader.NextError || pg.Parser.ParseError || Allocator.Error || pg.Conn.SendStandbyStatusUpdateError || Io.Writer.Error;

    pub fn readWAL(self: *@This()) !?types.Transaction {
        var transaction: ?types.Transaction = null;

        while(true) {
            const msg = self.conn.reader.next() catch |err| {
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

                            self.server_status = .XLogData;

                            if (transaction == null) transaction = .empty;

                            const start_lsn = mem.readInt(u64, msg.data[1..9][0..8], .big);
                            const server_timestamp = mem.readInt(i64, msg.data[17..25][0..8], .big);

                            self.last_timestamp = server_timestamp;

                            const payload = msg.data[25..];

                            const parse_response = try self.parser.parse(payload);

                            if (parse_response) |res| {
                                if (res.data) |row| {
                                    try transaction.?.rows.append(self.allocator, row);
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
                                    if (lsn > self.last_lsn) {
                                        self.last_lsn = lsn;

                                        try self.conn.sendStandbyStatusUpdate(lsn, server_timestamp);

                                        return transaction.?;
                                    }
                                } else {
                                    if (start_lsn > self.last_lsn) {
                                        try self.conn.sendStandbyStatusUpdate(start_lsn, server_timestamp);

                                        self.last_lsn = start_lsn;
                                    }
                                }
                            }
                        },
                        'k' => {
                            assert(msg.data.len >= 18);

                            self.server_status = .Keepalive;

                            const current_lsn = mem.readInt(u64, msg.data[1..9][0..8], .big);
                            const server_timestamp = mem.readInt(i64, msg.data[9..17][0..8], .big);
                            const reply_requested = msg.data[17];

                            if (current_lsn > self.last_lsn) {
                                self.last_lsn = current_lsn;
                            }
                            if (server_timestamp > self.last_timestamp) {
                                self.last_timestamp = server_timestamp;
                            }

                            if (reply_requested == 1) {
                                try self.conn.sendStandbyStatusUpdate(self.last_lsn, self.last_timestamp);
                            }
                        },
                        else => {}
                    }
                },
                'E' => {
                    const pg_err = pg.Error.init(msg.data);
                    std.log.debug("{s}", .{ pg_err.code});
                    const err_msg = try self.allocator.print("Error from server! Code: {s}, Message: {s}\n", .{pg_err.code, pg_err.message});
                    try std.Io.File.stderr().writeStreamingAll(self.io, err_msg);
                    return ReadWALError.PostgresReplicationError;
                },
                'c' => {
                    assert(msg.len == 4);

                    self.server_status = .CopyDone;

                    return null;
                },
                'C' => {
                    self.server_status = .CommandComplete;

                    return null;
                },
                'Z' => {
                    self.server_status = .ReadyForQuery;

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

    pub const SendCopyDoneError = pg.CopyDone.WriteError;

    pub fn sendCopyDone(self: *@This()) SendCopyDoneError!void {
        try pg.CopyDone.write(&self.conn.stream);
    }

    pub const ConnectError = pg.Conn.InitError || pg.Conn.AuthError;

    pub fn connect(self: *@This()) ConnectError!void {
        var conn = try self.allocator.create(pg.Conn);
        conn.* = pg.Conn.init(self.io, self.allocator, .{
            .host = self.config.host,
            .port = self.config.port,
            .database = self.config.database,
            .username = self.config.username,
            .password = self.config.password,
            .tls = self.config.sslmode,
            .application_name = self.config.application_name,
            .timeout_ms = self.config.timeout_ms,
            .startup_parameters = null,
        }) catch |err| {
            std.debug.print("Failed to connect: {}\n", .{err});
            return err;
        };
        errdefer self.allocator.destroy(conn);

        try conn.auth();

        self.conn = conn;
    }

    pub const ReconnectError = ConnectError;

    pub fn reconnect(self: *@This()) ReconnectError!void {
        self.conn.deinit();
        self.allocator.destroy(self.conn);

        try self.connect();
    }
};

test "PgClient: ensure read acknowledge" {
    // TODO: make this
}
