const std = @import("std");
const builtin = @import("builtin");

const os = std.os;
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const phantom = @import("phantom");

const ssl = @import("ssl");
const protocol = @import("protocol.zig");
const root = @import("root.zig");
const types = @import("types.zig");

const Error = @import("error.zig").Error;
const Message = @import("reader.zig").Message;
const Reader = @import("reader.zig").Reader;
const Stream = @import("stream.zig").Stream;
const SASL = @import("sasl.zig").SASL;

const sendTerminate = @import("stream.zig").sendTerminate;

pub const State = enum {
    idle,

    // something bad happened
    fail,

    // we're doing a query
    query,

    // we're in a transaction
    transaction,
};

pub const Conn = struct {
    pub const Config = struct {
        host: []const u8,
        port: ?u16,
        read_buffer: ?u16 = null,
        tls: ssl.TLS,
        timeout_ms: i32,

        username: []const u8,
        password: ?[]const u8,
        database: []const u8,
        application_name: []const u8,
        startup_parameters: ?std.hash_map.StringHashMap([]const u8),
    };

    // If we get a postgreSQL error, this will be set.
    err: ?Error,

    // The underlying data for err
    err_data: ?[]const u8,

    stream: Stream,

    // The current transation state, this is whatever the last ReadyForQuery
    // message told us
    state: State,

    // Used to read data from PG. Has its own buffer which can grow dynamically
    reader: Reader,

    allocator: mem.Allocator,

    io: Io,

    config: Config,

    pub const InitError = error{
    } || Stream.InitError || Reader.InitError;

    pub fn init(io: Io, allocator: mem.Allocator, config: Config) InitError!@This() {
        var stream = try Stream.init(allocator, io, .{
            .host = config.host,
            .port = config.port,
            .tls = config.tls,
        });
        errdefer stream.deinit(allocator);

        const reader = try Reader.init(allocator, config.read_buffer orelse 4096, stream);
        errdefer reader.deinit();

        return .{
            .err = null,
            .reader = reader,
            .stream = stream,
            .err_data = null,
            .state = .idle,
            .allocator = allocator,
            .io = io,
            .config = config,
        };
    }

    pub fn cancel(self: *@This()) void {
        self.stream.shutdown(.recv) catch {};
    }

    pub fn deinit(self: *@This()) void {
        if (self.err_data) |err_data| {
            self.allocator.free(err_data);
        }
        self.reader.deinit();

        sendTerminate(&self.stream, self.io);
        self.stream.deinit(self.allocator);
    }

    pub const AuthError = error{
    UnableToAuthenticate,
    UnexpectedDBMessage,
    } || SaslAuthError || Md5PasswordAuthError || PasswordAuthError || Reader.NextError || protocol.AuthenticationRequest.ParseError || protocol.StartupMessage.WriteError;

    pub fn auth(self: *@This()) AuthError!void {
        self.reader.startFlow(self.config.timeout_ms);

        // ignore errors on endFlow, because it's troublesome to handle, and only
        // something really bad (like OOM) can happen, and that'll surface again
        // as soon as the app tries to use the connection.
        defer self.reader.endFlow() catch |err| {
            std.debug.print("Error: unable to end flow: {s}\n", .{@errorName(err)});
        };

        // write our startup message
        try protocol.StartupMessage.write(self.allocator, &self.reader.stream, .{
            .username = self.config.username,
            .database = self.config.database,
            .application_name = self.config.application_name,
            .startup_parameters = self.config.startup_parameters
        });

        const init_msg = try self.reader.next();
        switch (init_msg.type) {
            'R' => {},
            'E' => {
                return self.setErr(init_msg.data);
            },
            else => return AuthError.UnexpectedDBMessage,
        }

        switch (try protocol.AuthenticationRequest.parse(init_msg.data)) {
            .ok => return,
            .sasl => |sasl| try self.saslAuth(sasl),
            .md5 => |salt| try self.md5PasswordAuth(salt),
            .password => try self.passwordAuth(self.config.password),
        }

        const final_msg = try self.reader.next();
        switch (final_msg.type) {
            'R' => {},
            'E' => {
                return self.setErr(final_msg.data);
            },
            else => return AuthError.UnexpectedDBMessage,
        }

        switch (try protocol.AuthenticationRequest.parse(final_msg.data)) {
            .ok => return,
            else => return AuthError.UnexpectedDBMessage,
        }

        while (true) {
            const msg = try self.read();
            switch (msg.type) {
                'Z' => {
                    return;
                },
                'K' => {}, // TODO: BackendKeyData
                else => return self.unexpectedDBMessage(),
            }
        }
    }

    const SaslAuthOpts = struct {
        request: protocol.AuthenticationRequest.SASL,
    };

    const SaslAuthError = error{
    UnexpectedSha,
    UnableToAuthenticate,
    InvalidSASLFlow,
    } || Reader.NextError || SetErrError
    || protocol.SASLInitialResponse.WriteError || protocol.AuthenticationSASLContinue.ParseError || protocol.SASLResponse.WriteError || protocol.AuthenticationSASLFinal.ParseError
    || SASL.Error || SASL.ServerResponseError || SASL.ClientFinalMessageError || SASL.VerifyServerFinalError;

    fn saslAuth(self: *@This(), request: protocol.AuthenticationRequest.SASL) SaslAuthError!void {
        if (!request.scram_sha_256) {
            return SaslAuthError.UnexpectedSha;
        }
        var sasl = try SASL.init(self.allocator, self.io);
        defer sasl.deinit();

        // send the client initial response
        try protocol.SASLInitialResponse.write(self.allocator, &self.reader.stream, sasl.client_first_message, "SCRAM-SHA-256");

        // read the server continue response
        const init_msg = try self.reader.next();
        switch (init_msg.type) {
            'R' => {},
            'E' => {
                return self.setErr(init_msg.data);
            },
            else => return SaslAuthError.InvalidSASLFlow,
        }
        const continue_data = try protocol.AuthenticationSASLContinue.parse(init_msg.data);
        try sasl.serverResponse(continue_data);

        // send the client final response
        const client_final_message = try sasl.clientFinalMessage(self.config.password orelse "");
        defer self.allocator.free(client_final_message);
        try protocol.SASLResponse.write(self.allocator, &self.reader.stream, client_final_message);

        // read the server final response
        const msg = try self.reader.next();
        switch (msg.type) {
            'R' => {},
            'E' => {
                return self.setErr(msg.data);
            },
            else => return SaslAuthError.InvalidSASLFlow,
        }
        const final_data = try protocol.AuthenticationSASLFinal.parse(msg.data);
        try sasl.verifyServerFinal(final_data);
    }

    const Md5PasswordAuthError = PasswordAuthError || Allocator.Error;

    fn md5PasswordAuth(self: *@This(), salt: []const u8) Md5PasswordAuthError!void {
        var hash: [16]u8 = undefined;

        var hasher = std.crypto.hash.Md5.init(.{});
        hasher.update(self.config.password orelse "");
        hasher.update(self.config.username);
        hasher.final(&hash);

        const hex_hash = std.fmt.bytesToHex(&hash, .lower);
        var hex_hasher = std.crypto.hash.Md5.init(.{});
        hex_hasher.update(&hex_hash);
        hex_hasher.update(salt);
        hex_hasher.final(&hash);

        const password = try self.allocator.print("md5{s}", .{&std.fmt.bytesToHex(&hash, .lower)});

        try self.passwordAuth(password);
    }

    const PasswordAuthError = protocol.PasswordMessage.WriteError;

    fn passwordAuth(self: *@This(), password: ?[]const u8) PasswordAuthError!void {
        try protocol.PasswordMessage.write(self.allocator, &self.reader.stream, password orelse "");
    }

    pub fn read(self: *@This()) !Message {
        var reader = &self.reader;
        while (true) {
            const msg = reader.next() catch |err| {
                self.state = .fail;
                return err;
            };
            switch (msg.type) {
                'Z' => {
                    self.state = switch (msg.data[0]) {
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
                    return self.setErr(msg.data);
                },
                else => return msg,
            }
        }
    }

    pub const SendStandbyStatusUpdateError = WriteError;

    pub fn sendStandbyStatusUpdate(self: *@This(), last_lsn: u64, server_timestamp: i64) SendStandbyStatusUpdateError!void {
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
        try self.write("d");
        try self.write(&msg_lenbuf);
        try self.write(&buf);
    }

    pub const WriteError = Stream.WriteAllError;

    pub fn write(self: *@This(), data: []const u8) WriteError!void {
        self.stream.writeAll(data) catch |err| {
            self.state = .fail;
            return err;
        };
    }

    pub const SetErrError = error{ PG, OutOfMemory };

    fn setErr(self: *@This(), data: []const u8) SetErrError {
        const allocator = self.allocator;

        // That means clearing out any previous duped error data we had
        if (self.err_data) |err_data| {
            allocator.free(err_data);
        }

        const owned = try allocator.dupe(u8, data);
        self.err_data = owned;
        self.err = Error.init(owned);
        return SetErrError.PG;
    }

    pub const UnexpectedDBMessageError = error{ UnexpectedDBMessage };

    pub fn unexpectedDBMessage(self: *@This()) UnexpectedDBMessageError {
        self.state = .fail;
        return UnexpectedDBMessageError.UnexpectedDBMessage;
    }

    fn canQuery(self: *const @This()) bool {
        const state = self.state;
        if (state == .idle or state == .transaction) {
            return true;
        }
        return false;
    }

    pub fn readyForQuery(self: *@This()) !void {
        const msg = try self.read();
        if (msg.type != 'Z') {
            return self.unexpectedDBMessage();
        }
    }

    pub const RecoverFromErrorError = error{ Canceled };
    // Drain the trailing ReadyForQuery after a server error so the connection
    // stays usable. Best-effort, but never swallow a cancellation.
    pub fn recoverFromError(self: *@This()) RecoverFromErrorError!void {
        self.readyForQuery() catch |err| {
            if (err == RecoverFromErrorError.Canceled) return RecoverFromErrorError.Canceled;
        };
    }
};

const t = @import("t.zig");
test "Conn: auth trust (no pass)" {
    testing.log_level = .err;
    defer testing.log_level = .warn;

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

    var conn = try Conn.init(io, allocator, .{
        .host = socket,
        .port = null,
        .database = "db",
        .username = "db_np",
        .password = null,
        .application_name = "Ergo test",
        .startup_parameters = null,
        .timeout_ms = 500,
        .tls = .off
    });
    defer conn.deinit();
    try conn.auth();
}

test "Conn: auth unknown user" {
    testing.log_level = .err;
    defer testing.log_level = .warn;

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


    var conn = try Conn.init(io, allocator, .{
        .host = socket,
        .port = null,
        .database = "db",
        .username = "does_not_exist",
        .password = "12345678",
        .application_name = "Ergo test",
        .startup_parameters = null,
        .timeout_ms = 500,
        .tls = .off
    });
    defer conn.deinit();

    try testing.expectError(Conn.AuthError.PG, conn.auth());
    try testing.expectEqual(true, std.mem.find(u8, conn.err.?.message, "user \"does_not_exist\"") != null);
}

test "Conn: auth cleartext password" {
    testing.log_level = .err;
    defer testing.log_level = .warn;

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

    {
        var conn = try Conn.init(io, allocator, .{
            .host = socket,
            .port = null,
            .database = "db",
            .username = "db_ro",
            .password = null,
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .off,
        });
        defer conn.deinit();
        try testing.expectError(Conn.AuthError.PG, conn.auth());
        try testing.expectEqualStrings("empty password returned by client", conn.err.?.message);
    }

    {
        var conn = try Conn.init(io, allocator, .{
            .host = socket,
            .port = null,
            .database = "db",
            .username = "db_ro",
            .password = "wrong",
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .off,
        });
        defer conn.deinit();
        try testing.expectError(Conn.AuthError.PG, conn.auth());
        try testing.expectEqualStrings("password authentication failed for user \"db_ro\"", conn.err.?.message);
    }

    {
        var conn = try Conn.init(io, allocator, .{
            .host = socket,
            .port = null,
            .database = "db",
            .username = "db_ro",
            .password = "12345678",
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .off,
        });
        defer conn.deinit();
        try conn.auth();
    }
}

test "Conn: auth scram-sha-256 password" {
    testing.log_level = .err;
    defer testing.log_level = .warn;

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

    {
        var conn = try Conn.init(io, allocator, .{
            .host = socket,
            .port = null,
            .database = "db",
            .username = "db_ro_scram_sha256",
            .password = null,
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .off,
        });
        defer conn.deinit();
        try testing.expectError(Conn.AuthError.PG, conn.auth());
        try testing.expectEqualStrings("password authentication failed for user \"db_ro_scram_sha256\"", conn.err.?.message);
    }

    {
        var conn = try Conn.init(io, allocator, .{
            .host = socket,
            .port = null,
            .database = "db",
            .username = "db_ro_scram_sha256",
            .password = "wrong",
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .off,
        });
        defer conn.deinit();
        try testing.expectError(Conn.AuthError.PG, conn.auth());
        try testing.expectEqualStrings("password authentication failed for user \"db_ro_scram_sha256\"", conn.err.?.message);
    }

    {
        var conn = try Conn.init(io, allocator, .{
            .host = socket,
            .port = null,
            .database = "db",
            .username = "db_ro_scram_sha256",
            .password = "12345678",
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .off
        });
        defer conn.deinit();
        try conn.auth();
    }
}

test "Conn: TLS required" {
    const allocator = testing.allocator;
    const io = testing.io;

    {
        var c = try Conn.init(io, allocator, .{
            .host = "localhost",
            .port = 5432,
            .database = "db",
            .username = "db_ro_ssl",
            .password = null,
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .off,
        });
        defer c.deinit();
        try testing.expectError(Conn.AuthError.PG, c.auth());
        try testing.expectEqual(true, std.mem.find(u8, c.err.?.message, "no encryption") != null);
    }

    {
        var c = try t.connect(allocator, io, .{
            .host = "localhost",
            .port = 5432,
            .database = "db",
            .username = "db_ro_ssl",
            .password = "12345678",
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = .require,
        });
        defer c.deinit();
    }
}

test "Conn: TLS verify-full" {
    const allocator = testing.allocator;
    const io = testing.io;

    {
        try testing.expectError(Conn.InitError.SSLCertificationVerificationError, Conn.init(io, allocator, .{
            .host = "localhost",
            .port = 5432,
            .database = "db",
            .username = "postgres",
            .password = null,
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = ssl.TLS{ .verify_full = null },
        }));
    }

    {
        var c = try t.connect(allocator, io, .{
            .host = "localhost",
            .port = 5432,
            .database = "db",
            .username = "db_ro_ssl",
            .password = "12345678",
            .application_name = "Ergo test",
            .startup_parameters = null,
            .timeout_ms = 500,
            .tls = ssl.TLS{ .verify_full = "infra/postgres/certs/ca.crt" },
        });
        defer c.deinit();
    }
}
