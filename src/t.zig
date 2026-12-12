const std = @import("std");

const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const ConnectionStates = @import("ConnectionManager.zig");
const postgres = @import("postgres/root.zig");

pub const AllTypesColumn = enum { 
    id,
    col_int2,
    col_int2_arr,
    col_int4,
    col_int4_arr,
    col_int8,
    col_int8_arr,
    col_float4,
    col_float4_arr,
    col_float8,
    col_float8_arr,
    col_bool,
    col_bool_arr,
    col_text,
    col_text_arr,
    col_bytea,
    col_bytea_arr,
    col_enum,
    col_enum_arr,
    col_uuid,
    col_uuid_arr,
    col_numeric,
    col_numeric_arr,
    col_timestamp,
    col_timestamp_arr,
    col_json,
    col_json_arr,
    col_jsonb,
    col_jsonb_arr,
    col_char,
    col_char_arr,
    col_charn,
    col_charn_arr,
    col_timestamptz,
    col_timestamptz_arr,
    col_cidr,
    col_cidr_arr,
    col_inet,
    col_inet_arr,
    col_macaddr,
    col_macaddr_arr,
    col_macaddr8,
    col_macaddr8_arr,
};

// pub const ChClient = struct {
//     allocator: mem.Allocator,
//     written_logs: std.ArrayList(types.Transaction) = .empty,
//
//     pub fn init(allocator: mem.Allocator) @This() {
//         return .{.allocator = allocator};
//     }
//
//     pub fn deinit(self: *@This()) void {
//         for (self.written_logs.items) |*item| item.deinit(self.allocator);
//         self.written_logs.deinit(self.allocator);
//     }
//
//     pub fn writeLog(self: *@This(), transactions: []types.Transaction) !void {
//         std.log.debug("writing log, transaction len: {d}", .{transactions.len});
//         var copy_slice = try self.allocator.alloc(types.Transaction, transactions.len);
//         for (transactions) |*transaction| {
//             var new_val: []const u8 = "null";
//             if (transaction.rows.items[0].columns.items[0].new_value != null) { new_val = transaction.rows.items[0].columns.items[0].new_value.?; }
//             std.log.debug("row len: {d}, table name: {s}, action: {d}, col len: {d}, first col name: {s}, first col new_value: {s}", .{transaction.rows.items.len, transaction.rows.items[0].table_name, transaction.rows.items[0].action, transaction.rows.items[0].columns.items.len,
//                 transaction.rows.items[0].columns.items[0].column_name,
//                 new_val
//             });
//         }
//         for (transactions, 0..) |*transaction, i| copy_slice[i] = try transaction.copy(self.allocator);
//
//         try self.written_logs.appendSlice(self.allocator, copy_slice);
//         self.allocator.free(copy_slice);
//     }
// };

// pub const TestPgClient = struct {
//     allocator: mem.Allocator,
//     io: Io,
//
//     responses: std.ArrayList(types.Transaction),
//     peek: u8 = 0,
//
//     opts: void,
//
//     server_status: pg.ServerPacket,
//     parser: pg.Parser,
//
//     conn: *bool,
//
//     pub fn init(allocator: mem.Allocator, io: Io, responses: std.ArrayList(types.Transaction)) PgClient.InitError!@This() {
//         const conn = try allocator.create(bool);
//         conn.* = true;
//         return .{
//             .allocator = allocator,
//             .io = io,
//             .responses = responses,
//             .opts = {},
//             .conn = conn,
//             .server_status = .ReadyForQuery,
//             .parser = .init(allocator),
//         };
//     }
//
//     pub fn cancel(self: *@This()) void {
//         self.conn.* = false;
//     }
//
//     pub fn deinit(self: *@This()) void {
//         self.allocator.destroy(self.conn);
//     }
//
//     pub fn startFlow(self: *@This(), wal: []const u8, timeout_ms: i32) PgClient.StartFlowError!void {
//         _ = timeout_ms;
//         _ = wal;
//         if (!self.conn.*) return PgClient.StartFlowError.WriteFailed;
//     }
//
//     pub fn endFlow(self: *@This(), wal: []const u8) PgClient.EndFlowError!void {
//         _ = wal;
//         if (!self.conn.*) return PgClient.EndFlowError.WriteFailed;
//     }
//
//     pub fn sendCopyDone(self: *@This()) PgClient.SendCopyDoneError!void {
//         self.server_status = .ReadyForQuery;
//     }
//
//     pub fn readWAL(self: *@This()) PgClient.ReadWALError!?types.Transaction {
//         if (self.peek == self.responses.items.len) {
//             return null;
//         }
//
//         self.server_status = .XLogData;
//         const response = self.responses.items[self.peek];
//         self.peek += 1;
//
//         return response;
//     }
//
//     pub fn connect(self: *@This()) PgClient.ConnectError!*bool {
//         const new_conn = try self.allocator.create(bool);
//         new_conn.* = true;
//         return new_conn;
//     }
//
//     pub fn reconnect(self: *@This()) PgClient.ReconnectError!void {
//         const new_conn = try self.allocator.create(bool);
//         new_conn.* = true;
//     }
// };

pub const ConnectionManager = struct {
    allocator: mem.Allocator,
    io: Io,

    state: ConnectionStates,
    reconnect_timeout_ms: ?i64,

    pub fn init(allocator: mem.Allocator, io: Io) @This() {
        return .{
            .allocator = allocator,
            .io = io,
            .state = .probing,
            .reconnect_timeout_ms = null,
        };
    }

    pub fn runProber(self: *@This()) !void {
        _ = self;
    }

    pub fn reportDisconnectAndWait(self: *@This()) !void {
        self.state = .probing;

        if (self.reconnect_timeout_ms) |timeout| {
            try Io.sleep(self.io, Io.Duration{ .nanoseconds = timeout * std.time.ns_per_ms }, .real);
        }
        self.state = .streaming;
    }
};

const random_bytes_count = 12;
const db_name_len = std.base64.url_safe.Encoder.calcSize(random_bytes_count);

pub fn randomDbName(allocator: Allocator, io: Io) Allocator.Error![]const u8 {
    var random_bytes: [random_bytes_count]u8 = undefined;
    io.random(&random_bytes);
    var db_name: [db_name_len]u8 = undefined;
    _ = std.base64.url_safe.Encoder.encode(&db_name, &random_bytes);

    var sanitized_db_name: [db_name_len]u8 = undefined;
    _ = mem.replace(u8, &db_name, "-", "_", &sanitized_db_name);

    return try allocator.dupe(u8, &sanitized_db_name);
}

pub fn createTestChDb(allocator: mem.Allocator, io: Io, db_name: []const u8) !void {
    // CH
    const ch_query = try std.fmt.allocPrint(allocator, "CREATE DATABASE IF NOT EXISTS {s}", .{db_name});
    defer allocator.free(ch_query);

    var ch_create_argv = [_][]const u8{ 
        "clickhouse-client", 
        "--host", "127.0.0.1",
        "--port", "9000",
        "--user", "default",
        "--password", "clickhouse",
        "--query", ch_query
    };
    const ch_create_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_create_argv,
    });
    defer {
        allocator.free(ch_create_result.stdout);
        allocator.free(ch_create_result.stderr);
    }

    if (ch_create_result.stderr.len > 0) {
        std.debug.print("Error: unable to create new ch db: {s}\n", .{ch_create_result.stderr});
        return error.CreateTestDbFailedError;
    }

    var ch_init_argv = [_][]const u8{ 
        "clickhouse-client", 
        "--host", "127.0.0.1",
        "--port", "9000",
        "--user", "default",
        "--password", "clickhouse",
	"--database", db_name,
	"--queries-file", "./infra/ch/init.sql"
    };
    const ch_init_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_init_argv,
    });
    defer {
        allocator.free(ch_init_result.stdout);
        allocator.free(ch_init_result.stderr);
    }

    if (ch_init_result.stderr.len > 0) {
        std.debug.print("Error: CH create db failed: {s}\n", .{ch_init_result.stderr});
        return error.CreateTestDbFailedInitError;
    }
}

pub fn createTestPgDb(allocator: mem.Allocator, io: Io, db_name: []const u8) !void {
    // PG
    const pg_query = try std.fmt.allocPrint(allocator, "CREATE DATABASE {s}", .{db_name});
    defer allocator.free(pg_query);

    var pg_env = try std.process.Environ.createMap(std.testing.environ, allocator);
    defer pg_env.deinit();
    try pg_env.put("PGPASSWORD", "postgres");

    var pg_create_argv = [_][]const u8{
        "psql",
        "-h", "127.0.0.1",
        "-p", "5432",
        "-U", "postgres",
        "-d", "postgres",
        "-q", "-t", "-A", // Formatting
        "-c", pg_query,
    };
    const pg_create_result = try std.process.run(allocator, io, .{ 
        .argv = &pg_create_argv,
        .environ_map = &pg_env, 
    });
    defer {
        allocator.free(pg_create_result.stdout);
        allocator.free(pg_create_result.stderr);
    }

    if (pg_create_result.term != .exited or pg_create_result.term.exited != 0 or pg_create_result.stderr.len > 0) {
        std.debug.print("Error: PSQL create failed: {s}\n", .{pg_create_result.stderr});
        return error.PsqlExecutionFailed;
    }

    var pg_init_argv = [_][]const u8{
        "psql",
        "-h", "127.0.0.1",
        "-p", "5432",
        "-U", "postgres",
        "-d", db_name,
        "-a",
        "-f", "./test_fixtures/create-schema.sql"
    };
    const pg_init_result = try std.process.run(allocator, io, .{ 
        .argv = &pg_init_argv,
        .environ_map = &pg_env, 
    });
    defer {
        allocator.free(pg_init_result.stdout);
        allocator.free(pg_init_result.stderr);
    }

    if (pg_init_result.term != .exited or pg_init_result.term.exited != 0 or pg_init_result.stderr.len > 0) {
        std.debug.print("Error: PSQL init failed: {s}\n", .{pg_init_result.stderr});
        return error.PsqlExecutionFailed;
    }
}

pub fn createTestDb(allocator: mem.Allocator, io: Io, db_name: []const u8) !void {
    try createTestChDb(allocator, io, db_name);
}

pub fn teardownTestChDb(allocator: mem.Allocator, io: Io, db_name: []const u8) !void {
    // CH
    const ch_query = try std.fmt.allocPrint(allocator, "DROP DATABASE {s}", .{db_name});
    defer allocator.free(ch_query);

    var ch_db_argv = [_][]const u8{ 
        "clickhouse-client", 
        "--host", "127.0.0.1",
        "--port", "9000",
        "--user", "default",
        "--password", "clickhouse",
        "--query", ch_query
    };
    const ch_db_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_db_argv,
    });
    defer {
        allocator.free(ch_db_result.stdout);
        allocator.free(ch_db_result.stderr);
    }

    if (ch_db_result.stderr.len > 0) {
        std.debug.print("Error: CH drop db failed: {s}\n", .{ch_db_result.stderr});
        return error.CreateTestDbFailedError;
    }
}

pub fn teardownTestPgDb(allocator: mem.Allocator, io: Io, db_name: []const u8, wal_name: []const u8) !void {
    // PG
    const pg_rep_query = try std.fmt.allocPrint(allocator, "SELECT pg_drop_replication_slot('{s}');", .{wal_name});
    defer allocator.free(pg_rep_query);
    
    const pg_db_query = try std.fmt.allocPrint(allocator, "DROP DATABASE {s}", .{db_name});
    defer allocator.free(pg_db_query);

    var pg_env = try std.process.Environ.createMap(std.testing.environ, allocator);
    defer pg_env.deinit();
    try pg_env.put("PGPASSWORD", "postgres");

    var pg_rep_argv = [_][]const u8{
        "psql",
        "-h", "127.0.0.1",
        "-p", "5432",
        "-U", "postgres",
        "-d", "postgres",
        "-q", "-t", "-A", // Formatting
        "-c", pg_rep_query,
    };
    const pg_rep_result = try std.process.run(allocator, io, .{ 
        .argv = &pg_rep_argv,
        .environ_map = &pg_env, 
    });
    defer {
        allocator.free(pg_rep_result.stdout);
        allocator.free(pg_rep_result.stderr);
    }

    if (pg_rep_result.term != .exited or pg_rep_result.term.exited != 0 or pg_rep_result.stderr.len > 0) {
        std.debug.print("Error: PSQL drop replication failed: {s}\n", .{pg_rep_result.stderr});
        return error.PsqlExecutionFailed;
    }

    var pg_db_argv = [_][]const u8{
        "psql",
        "-h", "127.0.0.1",
        "-p", "5432",
        "-U", "postgres",
        "-d", "postgres",
        "-q", "-t", "-A", // Formatting
        "-c", pg_db_query,
    };
    const pg_db_result = try std.process.run(allocator, io, .{ 
        .argv = &pg_db_argv,
        .environ_map = &pg_env, 
    });
    defer {
        allocator.free(pg_db_result.stdout);
        allocator.free(pg_db_result.stderr);
    }

    if (pg_db_result.term != .exited or pg_db_result.term.exited != 0 or pg_db_result.stderr.len > 0) {
        std.debug.print("Error: PSQL drop db failed: {s}\n", .{pg_db_result.stderr});
        return error.PsqlExecutionFailed;
    }
}

pub fn teardownTestDb(allocator: mem.Allocator, io: Io, db_name: []const u8) !void {
    try teardownTestChDb(allocator, io, db_name);
}

