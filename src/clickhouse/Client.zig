const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const mem = std.mem;
const Allocator = mem.Allocator;
const StringHashMap = std.StringHashMap;
const ArrayList = std.ArrayList;

const assert = std.debug.assert;

const ssl = @import("ssl");
const TLS = ssl.TLS;

const packet = @import("packet.zig");
const protocol = @import("protocol.zig");

const Column = @import("Column.zig");
const BulkInsert = @import("BulkInsert.zig");
const Error = @import("Error.zig");
const Transaction = @import("../Transaction.zig");
const Reader = @import("Reader.zig");
const Stream = @import("Stream.zig");
const Value = BulkInsert.Value;
const Writer = @import("Writer.zig");

pub const Client = @This();

allocator: mem.Allocator,
io: Io,

host: []const u8,
port: u16,
username: []const u8,
password: []const u8,
database: []const u8,
application_name: []const u8,
tls: TLS,
os_user: []const u8,
config: Config,

stream: ?Stream,

read_buffer: [8192]u8 = undefined,
write_buffer: [8192]u8 = undefined,

reader: Reader = undefined,
writer: Writer = undefined,

bulk_insert: BulkInsert,
server_info: ?protocol.ServerInfo,
last_error: ?*Error,

pub const Config = struct {
    keepalive: bool = true,
    keepalive_idle: ?u32 = 30,
    keepalive_interval: ?u32 = 10,
    keepalive_count: ?u32 = 3,
};

pub const InitError = Allocator.Error || ConnectError;

pub fn init(
    allocator: Allocator,
    io: Io,
    host: []const u8,
    port: u16,
    username: []const u8,
    password: []const u8,
    database: []const u8,
    application_name: []const u8,
    tls: TLS,
    os_user: []const u8,
    config: Config
    ) InitError!*Client {
    var client = try allocator.create(Client);
    client.* = .{
        .allocator = allocator,
        .io = io,
        .host = host,
        .port = port,
        .username = username,
        .password = password,
        .database = database,
        .application_name = application_name,
        .tls = tls,
        .os_user = os_user,
        .config = config,
        .stream = null,
        .bulk_insert = .init(allocator),
        .server_info = null,
        .last_error = null,
    };
    errdefer allocator.destroy(client);

    try client.connect();

    return client;
}

pub fn deinit(c: *Client) void {
    if (c.server_info) |*info| {
        info.deinit(c.allocator);
    }

    if (c.last_error) |err| {
        err.deinit();
    }

    if (c.stream) |stream| {
        stream.deinit(c.io);
    }

    c.bulk_insert.deinit();

    c.allocator.destroy(c);
}

pub const ConnectError = Stream.InitError || protocol.ClientHello.Error || protocol.ServerInfo.Error;

pub fn connect(c: *Client) ConnectError!void {
    c.stream = try .init(c.allocator, c.io, c.host, c.port, c.tls, .{
        .keepalive = c.config.keepalive,
        .keepalive_idle = c.config.keepalive_idle,
        .keepalive_interval = c.config.keepalive_interval,
        .keepalive_count = c.config.keepalive_count,
    });

    var stream_reader = c.stream.reader(&c.read_buffer);
    var stream_writer = c.stream.writer(&c.write_buffer);

    c.reader = .init(&stream_reader.interface);
    c.writer = .init(&stream_writer.interface);

    try protocol.ClientHello.write(c.writer.?, c.config);
    c.server_info = try protocol.ServerInfo.read(c.allocator, c.reader.?);
}

pub fn disconnect(c: *Client) void {
    if (c.stream) |stream| {
        stream.deinit(c.allocator);
    }

    c.stream = null;

    c.reader = undefined;
    c.writer = undefined;
}

fn ensureStream(c: *Client) !void {
    if (c.stream == null) {
        try c.connect();
    }
}

pub const TakeBlockError = Reader.Error;

pub fn takeBlock(c: *Client) TakeBlockError!void {
    try c.ensureStream();

    const revision = if (c.server_info) |info| info.revision else 0;

    if (revision >= 50264) {
        // table_name
        _ = try c.reader.readString();
    }

    while (true) {
        const field_num = try c.reader.readVarInt();
        if (field_num == 0) break;
        if (field_num == 1) {
            _ = try c.reader.takeByte(); // is_overflows
        } else if (field_num == 2) {
            _ = try c.reader.takeInt(i32, .little); // bucket_num
        }
    }

    const num_columns = try c.reader.readVarInt();
    _ = try c.reader.readVarInt(); 

    for (0..num_columns) |_| {
        _ = try c.reader.readString();
        _ = try c.reader.readString();
    }
}

pub const StartInsertError = error{
QueryFailed
} || Allocator.Error || Reader.Error || Writer.Error || Error.InitWithStackError;

pub fn startInsert(c: *Client, query_str: []const u8) StartInsertError!void {
    try c.ensureStream();

    // todo: this seems wrong (KSWA)
    const address = try c.allocator.print("[::ffff:127.0.0.1]:{d}", .{ c.config.port });
    defer c.allocator.free(address);

    const timestamp = Io.Clock.real.now(c.io).toMicroseconds();
    const query_id = try c.allocator.print("ergo_bulk_{d}", .{timestamp});
    defer c.allocator.free(query_id);

    try c.writer.writeVarInt(@intFromEnum(packet.ClientPacket.Query));
    try c.writer.writeString(query_id);

    try protocol.ClientInfo.write(
    c.writer,
    query_id,
    c.config.username,
    address,
    timestamp,
    c.os_user,
    c.config.application_name
    );

    try c.writer.writeString(""); // Empty settings
    try c.writer.writeString(""); // auth_hash

    try c.writer.writeVarInt(2); // stage: Complete
    try c.writer.writeVarInt(c.config.settings.compression_method); // compression enabled

    try c.writer.writeString(query_str);

    // Empty Data Block
    try c.writer.writeVarInt(@intFromEnum(packet.ClientPacket.Data));
    try c.writer.writeString(""); // Block name

    try c.writer.writeVarInt(1); // field: is_overflows
    try c.writer.writeInt(u8, 0, .little); // is_overflows
    try c.writer.writeVarInt(2); // field: bucket_num
    try c.writer.writeInt(i32, -1, .little); // bucket_num
    try c.writer.writeVarInt(0); // END

    try c.writer.writeVarInt(0); // columns = 0
    try c.writer.writeVarInt(0); // rows = 0
    try c.writer.flush();

    while (true) {
        const packet_type = try c.reader.readVarInt();
        switch (@as(packet.ServerPacket, @enumFromInt(packet_type))) {
            .Data => {
                return try c.takeBlock();
            },
            .TableColumns => {
                _ = try c.reader.readString();
                _ = try c.reader.readString();
            },
            .Exception => {
                const err_code = try c.reader.takeInt(u32, .little);
                const name = try c.reader.readString();
                _ = name;
                const msg = try c.reader.readString();
                const stack = try c.reader.readString();

                _ = try c.reader.takeByte();

                c.last_error = try Error.initWithStack(
                c.allocator,
                Error.Code.fromInt(err_code),
                msg,
                stack,
                );

                return StartInsertError.QueryFailed;
            },
            else => {}
        }
    }
}

pub const ProcessQueryResponseError = error{
QueryFailed
} || Reader.Error;

pub fn processQueryResponse(c: *Client) ProcessQueryResponseError!void {
    try c.ensureStream();

    while (true) {
        const packet_type = try c.reader.readVarInt();

        switch (@as(packet.ServerPacket, @enumFromInt(packet_type))) {
            .Data => {
                try c.takeBlock();
            },
            .Progress => {
                _ = try c.reader.takeInt(u64, .little); // rows
                _ = try c.reader.takeInt(u64, .little); // bytes
                _ = try c.reader.takeInt(u64, .little); // total_rows
                _ = try c.reader.takeInt(u64, .little); // written_rows
                _ = try c.reader.takeInt(u64, .little); // written_bytes
                _ = try c.reader.takeInt(u64, .little); // elapsed_ns
            },
            .TableColumns => {
                _ = try c.reader.readString();
                _ = try c.reader.readString();
            },
            .Log => {
                // table_name - always empty
                const table_name = try c.reader.readString();
                assert(std.mem.eql(u8, "", table_name));

                const num_columns = try c.reader.readVarInt();
                assert(num_columns == 8);

                const num_rows = try c.reader.readVarInt();

                var i: u32 = 0;
                while (i < num_rows) : (i += 1) {
                    // event_time
                    _ = try c.reader.takeInt(u32, .little);
                    // event_time_microseconds
                    _ = try c.reader.takeInt(u32, .little);
                    // host_name
                    _ = try c.reader.readString();
                    // query_id
                    _ = try c.reader.readString();
                    // thread_id
                    _ = try c.reader.takeInt(u64, .little);
                    // priority
                    _ = try c.reader.takeInt(i8, .little);
                    // source
                    _ = try c.reader.readString();
                    // text
                    _ = try c.reader.readString();
                }
            },
            .EndOfStream => {
                return;
            },
            .Exception => {
                const err_code = try c.reader.takeInt(u32, .little);
                _ = try c.reader.readString();
                const msg = try c.reader.readString();
                const stack = try c.reader.readString();

                _ = try c.reader.takeByte(); // has_nested

                c.last_error = try Error.initWithStack(
                c.allocator,
                Error.Code.fromInt(err_code),
                msg,
                stack,
            );

                return ProcessQueryResponseError.QueryFailed;
            },
            else => {},
        }
    }
}

pub fn writeLog(c: *Client, transactions: []Transaction) !void {
    defer c.bulk_insert.reset();

    c.startInsert("INSERT INTO entries FORMAT Native") catch |err| {
        if (err == error.QueryFailed) {
            std.debug.print("Error: Query failed, {s}\n", .{c.last_error.?.message});
        }
        return err;
    };

    for (transactions) |transaction| {
        for (transaction.rows.items) |row| {
            try c.insertRow(row, transaction.meta);
        }
    }

    // Flush any remaining rows
    try c.flush();

    if (c.last_error) |err| {
        std.debug.print("Error: Insert failed, {s}\n", .{err.message});
    }
}

pub fn insertRow(c: *Client, row: Transaction.Row, meta: Transaction.Meta) !void {
    var primary_keys: StringHashMap([]const u8) = .init(c.allocator);
    defer primary_keys.deinit();

    var changed_columns: ArrayList(Value) = .empty;
    try changed_columns.ensureUnusedCapacity(c.allocator, row.columns.items.len);
    defer changed_columns.deinit(c.allocator);

    var old_values: StringHashMap([]const u8) = .init(c.allocator);
    try old_values.ensureUnusedCapacity(@as(u32, @truncate(row.columns.items.len)));
    defer old_values.deinit();

    var new_values: StringHashMap([]const u8) = .init(c.allocator);
    try new_values.ensureUnusedCapacity(@as(u32, @truncate(row.columns.items.len)));
    defer new_values.deinit();

    for (row.columns.items) |col| {
        const column_name = col.column_name;
        const old_value = col.old_value;
        const new_value = col.new_value;

        if (col.is_key) {
            if (old_value) |val| {
                try primary_keys.put(column_name, val);
            } else if (new_value) |val| {
                try primary_keys.put(column_name, val);
            }
        }

        if (!col.has_changes) continue;

        changed_columns.appendAssumeCapacity(.{ .String = column_name });

        if (old_value) |val| {
            old_values.putAssumeCapacity(column_name, val);
        }

        if (new_value) |val| {
            new_values.putAssumeCapacity(column_name, val);
        }
    }

    const value = [10]Value{
        .{ .DateTime64 = meta.event_time.toMilliseconds() },
        .{ .UInt64 = meta.transaction_id },
        .{ .String = meta.user_id},
        .{ .LowCardinality = row.table_name },
        .{ .Enum8 = row.action },
        .{ .Map = primary_keys },
        .{ .Array = changed_columns.items },
        .{ .Map = old_values },
        .{ .Map = new_values },
        .{ .IPv4 = meta.ip_address },
    };

    if (try c.bulk_insert.addRow(&value)) try c.flush();
}

pub const FlushError = BulkInsert.FlushError;

pub fn flush(c: *Client) FlushError!void {
    c.bulk_insert.flush() catch |err| {
        std.debug.print("Error: Flush failed, {}\n", .{err});

        c.processQueryResponse() catch {};

        if (c.last_error) |e| {
            std.debug.print("SERVER EXCEPTION: {s}\n", .{e.message});
        }

        return err;
    };
}

pub fn endOfStream(c: *Client) !void {
    try c.ensureStream();

    try c.writer.writeVarInt(@intFromEnum(packet.ClientPacket.Data));
    try c.writer.writeString(""); // block name
    try c.writer.writeVarInt(1); // is_overflows
    try c.writer.writeInt(u8, 0, .little);
    try c.writer.writeVarInt(2); // bucket_num
    try c.writer.writeInt(i32, -1, .little);
    try c.writer.writeVarInt(0); // end block info

    try c.writer.writeVarInt(0); // num_columns = 0
    try c.writer.writeVarInt(0); // num_rows = 0
    try c.writer.flush();

    try c.processQueryResponse();
}

// Tests
fn setupMockClient(allocator: std.mem.Allocator, io: std.Io) !Client {
    return .{
        .allocator = allocator,
        .io = io,
        .config = .{
            .host = "localhost",
            .port = 9000,
            .username = "default",
            .password = "clickhouse",
            .database = "audit_log",
        },
        .stream = null,
        .stream_reader = null,
        .stream_writer = null,
        .reader = null,
        .writer = null,
        .server_info = null,
        .last_error = null,
        .os_user = "kswa",
    };
}

fn setupFixedReaderWriterMockClient(allocator: std.mem.Allocator, io: std.Io) !Client {
    var client = try setupMockClient(allocator, io);

    const buffer = try allocator.alloc(u8, 4096);

    client.reader = try allocator.create(std.Io.Reader);
    client.reader.?.* = std.Io.Reader.fixed(buffer);

    client.writer = try allocator.create(std.Io.Writer);
    client.writer.?.* = std.Io.Writer.fixed(buffer);

    return client;
}

fn teardownFixedReaderWriterMockClient(allocator: std.mem.Allocator, client: *Client) void {
    if (client.writer) |w| {
        allocator.free(w.buffer);
        allocator.destroy(w);
    }
    if (client.reader) |r| {
        allocator.destroy(r);
    }
    client.deinit();
}

fn writeMockDataBlock(c: *Client) !void {
    try c.writer.writeVarInt(1);
    try c.writer.writeByte(0); // is_overflows

    try c.writer.writeVarInt(2);
    try c.writer.writeInt(i32, 0, .little); // bucket_num

    try c.writer.writeVarInt(0);

    const num_columns = 10;
    const num_rows = 26;

    try c.writer.writeVarInt(num_columns);
    try c.writer.writeVarInt(num_rows);

    try writeColumnDefinition(c.writer, "event_time", "DateTime64");
    try writeColumnDefinition(c.writer, "transaction_id", "UInt64");
    try writeColumnDefinition(c.writer, "user_id", "String");
    try writeColumnDefinition(c.writer, "table_name", "LowCardinality(String)");
    try writeColumnDefinition(c.writer, "action", "Enum8('INSERT' = 1, 'UPDATE' = 2, 'DELETE' = 3)");
    try writeColumnDefinition(c.writer, "primary_keys", "Map(String, String)");
    try writeColumnDefinition(c.writer, "changed_columns", "Array(String)");
    try writeColumnDefinition(c.writer, "old_values", "Map(String, String)");
    try writeColumnDefinition(c.writer, "new_values", "Map(String, String)");
    try writeColumnDefinition(c.writer, "ip_address", "IPv4");
}

fn writeColumnDefinition(writer: Writer, name: []const u8, type_str: []const u8) Writer.Error!void {
    try writer.writeString(name);
    try writer.writeString(type_str);
}

const testing = std.testing;

test "ensureStream recover lost connect" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupMockClient(allocator, io);
    defer client.deinit();

    try std.testing.expect(client.stream == null);
    try std.testing.expect(client.stream_reader == null);
    try std.testing.expect(client.stream_writer == null);
    try std.testing.expect(client.reader == null);
    try std.testing.expect(client.writer == null);

    try client.ensureStream();

    try std.testing.expect(client.stream != null);
    try std.testing.expect(client.stream_reader != null);
    try std.testing.expect(client.stream_writer != null);
    try std.testing.expect(client.reader != null);
    try std.testing.expect(client.writer != null);
}

test "startInsert ensure correct query info" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var client = Client.init(allocator, io, .{
        .host = "localhost",
        .port = 9000,
        .username = "default",
        .password = "clickhouse",
        .database = "audit_log",
        .application_name = "Ergo test",
    }, os_user);
    defer client.deinit();

    try client.connect();
    defer client.disconnect();

    const block = try client.startInsert("INSERT INTO entries FORMAT Native");

    try std.testing.expectEqual(10, block.?.columns.len);
}

test "readBlock ensure correct read | non-null current_block" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try writeMockDataBlock(&client);

    // todo: redo this (KSWA)
    // const block = try client.readBlock();
    //
    // try testing.expect(block != null);
    // try testing.expectEqual(10, block.columns.len);
    // try testing.expectEqual(26, block.rows);
    // try testing.expectEqual(client.writer.?.end, client.reader.?.seek);
    //
    // try expectEqualColumnDefinition("event_time", "DateTime64", block.columns[0]);
    // try expectEqualColumnDefinition("transaction_id", "UInt64", block.columns[1]);
    // try expectEqualColumnDefinition("user_id", "String", block.columns[2]);
    // try expectEqualColumnDefinition("table_name", "LowCardinality(String)", block.columns[3]);
    // try expectEqualColumnDefinition("action", "Enum8('INSERT' = 1, 'UPDATE' = 2, 'DELETE' = 3)", block.columns[4]);
    // try expectEqualColumnDefinition("primary_keys", "Map(String, String)", block.columns[5]);
    // try expectEqualColumnDefinition("changed_columns", "Array(String)", block.columns[6]);
    // try expectEqualColumnDefinition("old_values", "Map(String, String)", block.columns[7]);
    // try expectEqualColumnDefinition("new_values", "Map(String, String)", block.columns[8]);
    // try expectEqualColumnDefinition("ip_address", "IPv4", block.columns[9]);
}

fn expectEqualColumnDefinition(name: []const u8, type_str: []const u8, column: Column) !void {
    try testing.expectEqualStrings(name, column.name);
    try testing.expectEqualStrings(type_str, column.type_name);
}

test "processQueryResponse ensure correct read | Data" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.Data));

    try writeMockDataBlock(&client);

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.EndOfStream));

    try client.processQueryResponse();

    try std.testing.expectEqual(10, client.current_block.columns.len);
    try std.testing.expectEqual(26, client.current_block.rows);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
}

test "processQueryResponse ensure correct read | Progress" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.Progress));
    try client.writer.writeInt(u64, 32, .little);
    try client.writer.writeInt(u64, 512, .little);
    try client.writer.writeInt(u64, 128, .little);
    try client.writer.writeInt(u64, 64, .little);
    try client.writer.writeInt(u64, 256, .little);
    try client.writer.writeInt(u64, 4096, .little);

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.EndOfStream));

    try client.processQueryResponse();

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
}

test "processQueryResponse ensure correct read | TableColumns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.TableColumns));
    try client.writer.writeString("Table name");
    try client.writer.writeString("Table desc");

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.EndOfStream));

    try client.processQueryResponse();

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
}

test "processQueryResponse ensure correct read | EndOfStream" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.EndOfStream));

    try client.processQueryResponse();

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
}

test "processQueryResponse ensure correct read | Exception" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try client.writer.writeVarInt(@intFromEnum(packet.ServerPacket.Exception));

    const err_code = 7;
    const err_name = "Test error name";
    const err_msg = "This is testing error handling";
    const err_stack = "PLACEHOLDER error stack";

    try client.writer.writeInt(u32, err_code, .little);
    try client.writer.writeString(err_name);
    try client.writer.writeString(err_msg);
    try client.writer.writeString(err_stack);

    try client.writer.writeByte(0); // has_nested

    var return_error: ?anyerror = null;
    client.processQueryResponse() catch |err| {
        return_error = err;
    };

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
    try std.testing.expectEqual(@as(Error, Error.QueryFailed), return_error.?);

    try std.testing.expect(client.last_error != null);
    try std.testing.expectEqual(Error.Code.ServerError, client.last_error.?.code);
    try std.testing.expectEqualStrings(err_msg, client.last_error.?.message);
    try std.testing.expectEqualStrings(err_stack, client.last_error.?.stack_trace.?);
}

test "writeLog" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var client = Client.init(allocator, io, .{
        .host = "localhost",
        .port = 9000,
        .username = "default",
        .password = "clickhouse",
        .database = "audit_log",
        .application_name = "Ergo test",
    }, os_user);
    defer client.deinit();

    try client.connect();
    defer client.disconnect();

    var audit_log = std.ArrayList(Transaction).empty;
    defer audit_log.deinit(allocator);
    try audit_log.ensureUnusedCapacity(allocator, 4);

    var rows: std.ArrayList(Transaction.Row) = .empty;
    // deinit through types.Transaction

    try rows.ensureUnusedCapacity(allocator, 4);

    var columns: std.ArrayList(Transaction.ColumnChange) = .empty;
    defer columns.deinit(allocator);

    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 1, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 2, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 3, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 1, .columns = columns, });

    audit_log.appendSliceAssumeCapacity(&[_]Transaction{
        .{
            .meta = .{
                .event_time = Io.Timestamp.fromNanoseconds(53634634000),
                .transaction_id = 10,
                .user_id = try allocator.dupe(u8, "42"),
                .ip_address = try allocator.dupe(u8, "192.168.1.50"),
            },
            .rows = rows,
        },
    });

    try client.writeLog(audit_log.items);
    defer for (audit_log.items) |*item| item.deinit(allocator);
}

test "insertRow ensure correct insertion" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var client = Client.init(allocator, io, .{
        .host = "localhost",
        .port = 9000,
        .username = "default",
        .password = "clickhouse",
        .database = "audit_log",
        .application_name = "Ergo test",
    }, os_user);
    defer client.deinit();

    try client.connect();

    var rows: std.ArrayList(Transaction.Row) = .empty;
    defer {
        for (rows.items) |*row| allocator.free(row.table_name);
        rows.deinit(allocator);
    }

    // todo: finish this (KSWA)
    const row: Transaction.Row = .{
        .table_name = try allocator.dupe(u8, "test.addresses"),
        .action = 2,
        .columns = .fromOwnedSlice([_]Transaction.ColumnChange{
            .{ .column_name = "address_line_1", .new_value = "1 Apple Park Way", .old_value = "Googleplex", .has_changes = true, .is_key = false },
            .{ .column_name = "postal_code", .new_value = "94043", .old_value = "95014", .has_changes = true, .is_key = false },
            .{ .column_name = "city", .new_value = "Cupertino", .old_value = "Mountain View", .has_changes = true, .is_key = false },
        }),
    };

    const meta: Transaction.Meta = .{
            .event_time = Io.Timestamp.fromNanoseconds(10000),
            .transaction_id = 793,
            .user_id = try allocator.dupe(u8, "42"),
            .ip_address = try allocator.dupe(u8, "192.168.1.50"),
        };

    defer {
        allocator.free(meta.user_id);
        allocator.free(meta.ip_address);
    }

    var bulk: BulkInsert = .init(allocator);
    defer bulk.deinit();

    client.startInsert("INSERT INTO entries FORMAT Native") catch |err| {
        if (err == error.QueryFailed) {
            std.debug.print("Error: Query failed, {s}\n", .{client.last_error.?.message});
        }
        return err;
    };

    try client.insertRow(&bulk, row, meta);
    try client.flush();

    client.endOfStream() catch |err| {
        std.debug.print("Error: Close failed, {}\n", .{err});
        if (client.last_error) |e| {
            std.debug.print("SERVER EXCEPTION: {s}\n", .{e.message});
        }
        return err;
    };

    // todo: assert (KSWA)
    try testing.expectEqual(false);
}

