const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const mem = std.mem;
const Allocator = mem.Allocator;
const StringHashMap = std.StringHashMap;
const ArrayList = std.ArrayList;

const assert = std.debug.assert;

const phantom = @import("phantom");
const ssl = @import("ssl");

const TLS = ssl.TLS;

const protocol = @import("protocol.zig");

const Column = @import("Column.zig");
const CompressedData = @import("CompressedData.zig");
const BulkInsert = @import("BulkInsert.zig");
const ServerError = @import("ServerError.zig");
const Transaction = @import("../audit/Transaction.zig");
const RowChange = @import("../audit/RowChange.zig");
const Reader = @import("Reader.zig");
const Stream = @import("Stream.zig");
const Value = BulkInsert.Value;
const Writer = @import("Writer.zig");

const START_INSERT_SQL = "INSERT INTO entries FORMAT Native";

pub const Client = @This();

allocator: mem.Allocator,
io: Io,

host: []const u8,
port: u16,
tls: TLS,
username: []const u8,
password: []const u8,
database: []const u8,
application_name: []const u8,
os_user: []const u8,
opts: Opts,

stream: ?*Stream = null,

read_buffer: [8192]u8 = undefined,
write_buffer: [8192]u8 = undefined,

stream_reader: Stream.Reader = undefined,
stream_writer: Stream.Writer = undefined,

reader: Reader = undefined,
writer: Writer = undefined,

bulk_insert: BulkInsert,
server_info: ?protocol.ServerInfo = null,
revision: u64 = undefined,

err: ?*ServerError = null,

pub const Opts = struct {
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
    tls: TLS,
    username: []const u8,
    password: []const u8,
    database: []const u8,
    application_name: []const u8,
    os_user: []const u8,
    opts: Opts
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
        .opts = opts,
        .bulk_insert = .init(allocator),
    };
    errdefer allocator.destroy(client);

    try client.connect();

    return client;
}

// for testing
pub fn fixed(buf: []u8) Client {
    var fixed_reader = Io.Reader.fixed(buf);
    var fixed_writer = Io.Writer.fixed(buf);

    return .{
        .allocator = undefined,
        .io = undefined,
        .host = undefined,
        .port = undefined,
        .username = undefined,
        .password = undefined,
        .database = undefined,
        .application_name = undefined,
        .tls = undefined,
        .os_user = undefined,
        .opts = undefined,
        .reader = .init(&fixed_reader),
        .writer = .init(&fixed_writer),
        .bulk_insert = undefined,
    };
}

pub fn deinit(c: *Client) void {
    c.disconnect();

    c.bulk_insert.deinit();

    c.allocator.destroy(c);
}

const ConnectError = Stream.InitError || protocol.ClientHello.Error || protocol.ServerInfo.Error;

fn connect(c: *Client) ConnectError!void {
    c.stream = try .init(c.allocator, c.io, c.host, c.port, c.tls, .{
        .keepalive = c.opts.keepalive,
        .keepalive_idle = c.opts.keepalive_idle,
        .keepalive_interval = c.opts.keepalive_interval,
        .keepalive_count = c.opts.keepalive_count,
    });
    errdefer c.stream.?.deinit();

    c.stream_reader = c.stream.?.reader(&c.read_buffer);
    c.stream_writer = c.stream.?.writer(&c.write_buffer);

    c.reader = .init(&c.stream_reader.interface);
    c.writer = .init(&c.stream_writer.interface);

    try protocol.ClientHello.write(&c.writer, c.username, c.password, c.database, c.application_name);
    c.server_info = try protocol.ServerInfo.take(c.allocator, &c.reader);
    c.revision = @min(protocol.PROTOCOL_VERSION, c.server_info.?.revision);
}


pub const EnsureStreamError = ConnectError;

fn ensureStream(c: *Client) EnsureStreamError!void {
    if (c.stream == null) {
        c.disconnect();
        try c.connect();
    }
}

pub const ReconnectError = ConnectError;

pub fn reconnect(c: *Client) ReconnectError!void {
    c.disconnect();
    try c.connect();
}

pub fn disconnect(c: *Client) void {
    if (c.server_info) |*info| {
        info.deinit(c.allocator);
    }

    if (c.err) |err| {
        err.deinit();
    }

    if (c.stream) |stream| {
        stream.deinit();
    }

    c.stream = null;

    c.stream_reader = undefined;
    c.stream_writer = undefined;

    c.reader = undefined;
    c.writer = undefined;
}

pub const WriteLogError = StartInsertError || InsertRowError || FlushError;

pub fn writeLog(c: *Client, transactions: []Transaction) WriteLogError!void {
    defer c.bulk_insert.reset();

    c.startInsert() catch |err| {
        if (err == StartInsertError.QueryFailed) {
            if (c.err) |e| e.log();
        }
        return err;
    };

    for (transactions) |transaction| for (transaction.changes.items) |row| {
            try c.insertRow(row, transaction.meta);
    };

    // Flush any remaining rows
    try c.flushBulk();

    var data = try protocol.Data.serialize(c.allocator, &.{}, 0);
    defer data.deinit(c.allocator);

    try c.writer.writeVarInt(@backingInt(protocol.ClientPacket.Data));
    try c.writer.writeString("");

    try data.write(c.allocator, &c.writer, .LZ4);

    try c.flush();

    try c.processQueryResponse();
}

pub const StartInsertError = error{
QueryFailed
} || Allocator.Error || Reader.Error || Writer.Error || ServerError.Error || EnsureStreamError || FlushError || protocol.Data.WriteError;

pub fn startInsert(c: *Client) StartInsertError!void {
    try c.ensureStream();

    const address = try c.allocator.print("{f}", .{ c.stream.?.localAddress() });
    defer c.allocator.free(address);

    const timestamp = Io.Clock.real.now(c.io).toMicroseconds();
    const query_id = try c.allocator.print("ergo_bulk_{d}", .{timestamp});
    defer c.allocator.free(query_id);

    try c.writer.writeVarInt(@backingInt(protocol.ClientPacket.Query));
    try c.writer.writeString(query_id);

    try protocol.ClientInfo.write(
    &c.writer,
    query_id,
    c.username,
    address,
    timestamp,
    c.os_user,
    c.application_name
    );

    try c.writer.writeString(""); // Empty settings
    try c.writer.writeString(""); // auth_hash

    try c.writer.writeVarInt(2); // stage: Complete
    try c.writer.writeVarInt(1); // compression enabled

    try c.writer.writeString(START_INSERT_SQL);

    var data = try protocol.Data.serialize(c.allocator, &.{}, 0);
    defer data.deinit(c.allocator);

    try c.writer.writeVarInt(@backingInt(protocol.ClientPacket.Data));
    try c.writer.writeString(""); // table name, outside compression
    
    try data.write(c.allocator, &c.writer, .LZ4);

    try c.flush();

    try c.processQueryResponse();
}

pub const InsertRowError = Allocator.Error || BulkInsert.AddRowError || FlushError;

pub fn insertRow(c: *Client, row: RowChange, meta: Transaction.Meta) !void {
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
        const column_name = col.column.name;
        const old_value = col.old_value;
        const new_value = col.new_value;

        if (col.column.is_key) {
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
        .{ .Enum8 = @backingInt(row.action) },
        .{ .Map = primary_keys },
        .{ .Array = changed_columns.items },
        .{ .Map = old_values },
        .{ .Map = new_values },
        .{ .IPv4 = meta.ip_address },
    };

    if (try c.bulk_insert.addRow(&value)) try c.flushBulk();
}

pub const FlushError = BulkInsert.FlushError || ProcessQueryResponseError || Writer.Error;

pub fn flush(c: *Client) FlushError!void {
    c.writer.flush() catch |err| {
        std.debug.print("Error: Flush failed, {}\n", .{err});

        try c.processQueryResponse();

        if (c.err) |e| e.log();

        return err;
    };
}

pub fn flushBulk(c: *Client) FlushError!void {
    c.bulk_insert.flush(&c.writer) catch |err| {
        std.debug.print("Error: Flush failed, {}\n", .{err});

        try c.processQueryResponse();

        if (c.err) |e| e.log();

        return err;
    };
}

pub const ProcessQueryResponseError = error{
QueryFailed
} || Reader.Error || EnsureStreamError || protocol.Data.TakeError || protocol.Progress.Error || protocol.TableColumns.Error || protocol.Log.Error || protocol.Exception.Error || protocol.ProfileInfo.Error || protocol.ProfileEvents.Error;

pub fn processQueryResponse(c: *Client) ProcessQueryResponseError!void {
    try c.ensureStream();

    while (true) {
        const packet_type = try c.reader.takeVarInt();

        switch (@as(protocol.ServerPacket, @fromBackingInt(packet_type))) {
            .Data => {
                try protocol.Data.discard(&c.reader, c.revision);
                return;
            },
            .Progress => try protocol.Progress.discard(&c.reader),
            .TableColumns => try protocol.TableColumns.discard(&c.reader),
            .Log => try protocol.Log.discard(&c.reader),
            .EndOfStream => return,
            .Exception => {
                c.err = try protocol.Exception.take(c.allocator, &c.reader);

                return ProcessQueryResponseError.QueryFailed;
            },
            .ProfileInfo => try protocol.ProfileInfo.discard(&c.reader, c.revision),
            .ProfileEvents => try protocol.ProfileEvents.discard(&c.reader, c.revision),
            else => {},
        }
    }
}

const testing = std.testing;

test "ensureStream recover lost connect" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var template = try phantom.ClickhouseTemplate.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template", "/tmp/ergo");
    defer template.deinit();

    var instance = try template.spawn(.{ .log_level = .err });
    defer instance.deinit();

    var client = try Client.init(
    allocator, 
    io, 
    "localhost", 
    instance.endpoint.port, 
    .off, 
    "default", 
    "clickhouse", 
    "audit_log", 
    "ergo", 
    "kswa", 
    .{});
    defer client.deinit();

    client.stream.?.deinit();
    client.stream = null;

    try client.ensureStream();

    try std.testing.expect(client.stream != null);
}

test "startInsert ensure correct query info" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var template = try phantom.ClickhouseTemplate.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template", "/tmp/ergo");
    defer template.deinit();

    var instance = try template.spawn(.{ .log_level = .err });
    defer instance.deinit();

    var client = try Client.init(
    allocator, 
    io, 
    "localhost", 
    instance.endpoint.port, 
    .off, 
    "default", 
    "clickhouse", 
    "audit_log", 
    "ergo", 
    os_user, 
    .{});
    defer client.deinit();

    try client.startInsert();

    var data = try protocol.Data.serialize(allocator, &.{}, 0);
    defer data.deinit(allocator);

    try client.writer.writeVarInt(@backingInt(protocol.ClientPacket.Data));
    try client.writer.writeString("");

    try data.write(allocator, &client.writer, .LZ4);

    try client.flush();

    try std.testing.expect(client.err == null);
}

test "writeLog" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var template = try phantom.ClickhouseTemplate.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template", "/tmp/ergo");
    defer template.deinit();

    var instance = try template.spawn(.{ .log_level = .err });
    defer instance.deinit();

    var client = try Client.init(
    allocator,
    io,
    "localhost",
    instance.endpoint.port,
    .off,
    "default",
    "clickhouse",
    "audit_log",
    "Ergo test",
    os_user,
    .{});
    defer client.deinit();

    var audit_log = std.ArrayList(Transaction).empty;
    defer audit_log.deinit(allocator);
    try audit_log.ensureUnusedCapacity(allocator, 4);

    var rows: std.ArrayList(RowChange) = .empty;
    // todo: redo this, owner deinit (KSWA)
    // deinit through Transaction

    try rows.ensureUnusedCapacity(allocator, 4);

    var columns: std.ArrayList(RowChange.ColumnChange) = .empty;
    defer columns.deinit(allocator);

    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = .insert, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = .update, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = .delete, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = .insert, .columns = columns, });

    audit_log.appendSliceAssumeCapacity(&[_]Transaction{
        .{
            .meta = .{
                .event_time = Io.Timestamp.fromNanoseconds(53634634000),
                .transaction_id = 10,
                .user_id = try allocator.dupe(u8, "42"),
                .ip_address = try allocator.dupe(u8, "192.168.1.50"),
            },
            .changes = rows,
        },
    });
    defer for (audit_log.items) |*item| item.deinit(allocator);

    try client.writeLog(audit_log.items);
}

test "insertRow ensure correct insertion" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var template = try phantom.ClickhouseTemplate.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template", "/tmp/ergo");
    defer template.deinit();

    var instance = try template.spawn(.{ .log_level = .err });
    defer instance.deinit();

    var client = try Client.init(
    allocator,
    io,
    "localhost",
    instance.endpoint.port,
    .off,
    "default",
    "clickhouse",
    "audit_log",
    "Ergo test",
    os_user,
    .{});
    defer client.deinit();

    var rows: std.ArrayList(RowChange) = .empty;
    defer {
        for (rows.items) |*row| allocator.free(row.table_name);
        rows.deinit(allocator);
    }

    {
        var columns = [_]RowChange.ColumnChange{
            .{ .column = .{ .name = "id", .is_key = true }, .new_value = "1", .old_value = "1", .has_changes = false },
            .{ .column = .{ .name = "address_line_1", .is_key = false }, .new_value = "1 Apple Park Way", .old_value = "Googleplex", .has_changes = true },
            .{ .column = .{ .name = "postal_code", .is_key = false }, .new_value = "95014", .old_value = "94043", .has_changes = true },
            .{ .column = .{ .name = "city", .is_key = false }, .new_value = "Cupertino", .old_value = "Mountain View", .has_changes = true },
        };

        // todo: finish this (KSWA)
        const row: RowChange = .{
            .table_name = try allocator.dupe(u8, "public.addresses"),
            .action = .update,
            .columns = .fromOwnedSlice(&columns),
        };

        try rows.append(allocator, row);
    }

    {
        var columns = [_]RowChange.ColumnChange{
            .{ .column = .{ .name = "id", .is_key = true }, .new_value = null, .old_value = "1", .has_changes = true },
            .{ .column = .{ .name = "address_line_1", .is_key = false }, .new_value = null, .old_value = "1 Apple Park Way", .has_changes = true },
            .{ .column = .{ .name = "postal_code", .is_key = false }, .new_value = null, .old_value = "95014", .has_changes = true },
            .{ .column = .{ .name = "city", .is_key = false }, .new_value = null, .old_value = "Cupertino", .has_changes = true },
            .{ .column = .{ .name = "country", .is_key = false }, .new_value = null, .old_value = "US", .has_changes = true },
        };

        const row: RowChange = .{
            .table_name = try allocator.dupe(u8, "public.addresses"),
            .action = .delete,
            .columns = .fromOwnedSlice(&columns),
        };

        try rows.append(allocator, row);
    }

    {
        var columns = [_]RowChange.ColumnChange{
            .{ .column = .{ .name = "id", .is_key = true }, .new_value = "1", .old_value = null, .has_changes = true },
            .{ .column = .{ .name = "address_line_1", .is_key = false }, .new_value = "1 Apple Park Way", .old_value = null, .has_changes = true },
            .{ .column = .{ .name = "postal_code", .is_key = false }, .new_value = "95014", .old_value = null, .has_changes = true },
            .{ .column = .{ .name = "city", .is_key = false }, .new_value = "Cupertino", .old_value = null, .has_changes = true },
            .{ .column = .{ .name = "country", .is_key = false }, .new_value = "US", .old_value = null, .has_changes = true, },
        };

        const row: RowChange = .{
            .table_name = try allocator.dupe(u8, "public.locations"),
            .action = .insert,
            .columns = .fromOwnedSlice(&columns),
        };

        try rows.append(allocator, row);
    }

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

    var transactions = [_]Transaction{
        .{ .meta = meta, .changes = rows },
    };

    try client.writeLog(&transactions);

    const port = try allocator.print("{d}", .{ instance.endpoint.port });
    defer allocator.free(port);

    var ch_assert_argv = [_][]const u8{ 
        "clickhouse-client", 
        "--host", "127.0.0.1",
        "--port", port,
        "--user", "default",
        "--password", "clickhouse",
        "--database", "audit_log",
        "--query", "SELECT action, table_name, primary_keys, changed_columns, old_values, new_values, user_id, ip_address FROM entries ORDER BY primary_keys, action DESC" 
    };
    const ch_assert_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_assert_argv,
    });
    defer {
        allocator.free(ch_assert_result.stdout);
        allocator.free(ch_assert_result.stderr);
    }

    if (ch_assert_result.term != .exited or ch_assert_result.term.exited != 0 or ch_assert_result.stderr.len > 0) {
        std.debug.print("Error: unable to select ch data: {s}\n", .{ch_assert_result.stderr});
        return error.ChSelectError;
    }

    try testing.expectEqualStrings(
        "DELETE\tpublic.addresses\t{'id':'1'}\t['id','address_line_1','postal_code','city','country']\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','id':'1','country':'US','postal_code':'95014'}\t{}\t42\t192.168.1.50\n" ++
        "UPDATE\tpublic.addresses\t{'id':'1'}\t['address_line_1','postal_code','city']\t{'address_line_1':'Googleplex','city':'Mountain View','postal_code':'94043'}\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','postal_code':'95014'}\t42\t192.168.1.50\n" ++
        "INSERT\tpublic.locations\t{'id':'1'}\t['id','address_line_1','postal_code','city','country']\t{}\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','id':'1','country':'US','postal_code':'95014'}\t42\t192.168.1.50\n",
        ch_assert_result.stdout,
    );
}
