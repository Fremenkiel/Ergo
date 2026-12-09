const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const net = Io.net;
const mem = std.mem;
const Allocator = mem.Allocator;

const assert = std.debug.assert;

const packet = @import("packet.zig");
const protocol = @import("protocol.zig");

const Block = @import("Block.zig");
const Error = @import("Error.zig");
const Transaction = @import("Transaction.zig");
const Reader = @import("Reader.zig");
const Writer = @import("Writer.zig");

pub const Client = @This();

allocator: mem.Allocator,
io: Io,

config: Config,

os_user: []const u8,

stream: ?net.Stream,

reader: Reader = undefined,
writer: Writer = undefined,

read_buf: [8192]u8 = undefined,
write_buf: [4096]u8 = undefined,

current_block: Block,
server_info: ?protocol.ServerInfo,
last_error: ?*Error,

pub const Config = struct {
};

pub fn init(allocator: Allocator, io: Io, config: Config, os_user: []const u8) Client {
    return .{
        .allocator = allocator,
        .io = io,
        .config = config,
        .stream = null,
        .current_block = .init(allocator),
        .server_info = null,
        .last_error = null,
        .os_user = os_user,
    };
}

pub fn deinit(c: *Client) void {
    c.current_block.deinit();
    if (c.server_info) |*info| {
        info.deinit(c.allocator);
    }
    if (c.last_error) |err| {
        err.deinit();
    }
    if (c.stream) |stream| {
        stream.close(c.io);
    }
}

pub fn connect(c: *Client) !void {
    const is_unix = c.config.host.len > 0 and c.config.host[0] == '/';

    const stream = try blk: {
        if (is_unix) {
            if (comptime Io.net.has_unix_sockets == false or std.posix.AF == void) {
                return error.UnixPathNotSupported;
            }
            const addr: Io.net.UnixAddress = try .init(c.config.host);
            break :blk addr.connect(c.io);
        }
        const hostname: Io.net.HostName = try .init(c.config.host);
        break :blk hostname.connect(c.io, c.config.port, .{ .mode = .stream });
    };
    errdefer stream.close(c.io);

    c.stream = stream;

    var reader = stream.reader(c.io, &c.read_buf);
    c.reader = .init(&reader.interface);

    var writer = stream.writer(c.io, &c.write_buf);
    c.writer = .init(&writer.interface);

    try protocol.ClientHello.write(c.writer.?, c.config);
    c.server_info = try protocol.ServerInfo.read(c.allocator, c.reader.?);
}

pub fn disconnect(c: *Client) void {
    if (c.stream) |stream| {
        stream.close(c.io);
    }

    c.stream = null;

    c.reader = undefined;
    c.writer = undefined;

    c.read_buf = undefined;
    c.write_buf = undefined;
}

fn ensureStream(c: *Client) !void {
    if (c.stream == null) {
        try c.connect();
    }
}

pub fn readBlock(c: *Client) !void {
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
    const num_rows = try c.reader.readVarInt(); 

    c.current_block.rows = num_rows;
    for (0..num_columns) |_| {
        const col_name = try c.reader.readString();
        const col_type_str = try c.reader.readString();

        try c.current_block.addColumn(col_name, col_type_str);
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
                try c.readBlock();
                return; // Schema received, ready for bulk push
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

pub fn processQueryResponse(self: *ChClient) !void {
    try self.ensureStream();

    while (true) {
        const packet_type = try ch.protocol.readVarInt(self.reader.?);

        switch (@as(ch.packet.ServerPacket, @enumFromInt(packet_type))) {
            .Data => {
                try self.readBlock();
            },
            .Progress => {
                _ = try self.reader.?.takeInt(u64, .little); // rows
                _ = try self.reader.?.takeInt(u64, .little); // bytes
                _ = try self.reader.?.takeInt(u64, .little); // total_rows
                _ = try self.reader.?.takeInt(u64, .little); // written_rows
                _ = try self.reader.?.takeInt(u64, .little); // written_bytes
                _ = try self.reader.?.takeInt(u64, .little); // elapsed_ns
            },
            .TableColumns => {
                _ = try ch.protocol.readString(self.reader.?);
                _ = try ch.protocol.readString(self.reader.?);
            },
            .Log => {
                // table_name - always empty
                const table_name = try ch.protocol.readString(self.reader.?);
                assert(std.mem.eql(u8, "", table_name));

                const num_columns = try ch.protocol.readVarInt(self.reader.?);
                assert(num_columns == 8);

                const num_rows = try ch.protocol.readVarInt(self.reader.?);

                var i: u32 = 0;
                while (i < num_rows) : (i += 1) {
                    // event_time
                    _ = try self.reader.?.takeInt(u32, .little);
                    // event_time_microseconds
                    _ = try self.reader.?.takeInt(u32, .little);
                    // host_name
                    _ = try ch.protocol.readString(self.reader.?);
                    // query_id
                    _ = try ch.protocol.readString(self.reader.?);
                    // thread_id
                    _ = try self.reader.?.takeInt(u64, .little);
                    // priority
                    _ = try self.reader.?.takeInt(i8, .little);
                    // source
                    _ = try ch.protocol.readString(self.reader.?);
                    // text
                    _ = try ch.protocol.readString(self.reader.?);
                }
            },
            .EndOfStream => {
                return;
            },
            .Exception => {
                const err_code = try self.reader.?.takeInt(u32, .little);
                _ = try ch.protocol.readString(self.reader.?);
                const msg = try ch.protocol.readString(self.reader.?);
                const stack = try ch.protocol.readString(self.reader.?);

                _ = try self.reader.?.takeByte(); // has_nested

                self.last_error = try ch.ch_error.Error.initWithStack(
                self.allocator,
                ch.ch_error.ErrorCode.fromInt(err_code),
                msg,
                stack,
            );

                return ch.ChError.QueryFailed;
            },
            else => {},
        }
    }
}

pub fn writeLog(self: *@This(), transactions: []types.Transaction) !void {
    var bulk: ch.BulkInsert = try .init(self.allocator, "entries", &column_definition, 1000);
    defer bulk.deinit();

    self.startInsert("INSERT INTO entries FORMAT Native") catch |err| {
        if (err == error.QueryFailed) {
            std.debug.print("Error: Query failed, {s}\n", .{self.last_error.?.message});
        }
        return err;
    };

    var insert_values = try InsertValues.init(self.allocator);
    defer insert_values.deinit();

    for (transactions) |transaction| {
        for (transaction.rows.items) |row| {
            insert_values.clearRetainingCapacity();

            try insert_values.parseRow(row);

            try self.insertRow(&bulk, row.table_name, row.action, transaction.meta, insert_values);
        }
    }

    // Flush any remaining rows
    bulk.flush(self.io, self.stream.?) catch |err| {
        std.debug.print("Error: Flush failed, {}\n", .{err});
        self.processQueryResponse() catch {};
        if (self.last_error) |e| {
            std.debug.print("SERVER EXCEPTION: {s}\n", .{e.message});
        }
        return err;
    };

    self.endOfStream() catch |err| {
        std.debug.print("Error: Close failed, {}\n", .{err});
        if (self.last_error) |e| {
            std.debug.print("SERVER EXCEPTION: {s}\n", .{e.message});
        }
        return err;
    };

    if (self.last_error) |err| {
        std.debug.print("Error: Insert failed, {s}\n", .{err.message});
    }
}

pub fn insertRow(self: *@This(), bulk: *ch.BulkInsert, table_name: []const u8, action: i8, meta: types.TransactionMeta, insert_values: InsertValues) !void {
    const values = [_]ch.bulk_insert.Value{
        .{ .DateTime64 = meta.event_time.toMilliseconds() },
        .{ .UInt64 = meta.transaction_id },
        .{ .String = meta.user_id},
        .{ .LowCardinality = table_name },
        .{ .Enum8 = action },
        .{ .Map = insert_values.primary_keys },
        .{ .Array = insert_values.changed_columns.items },
        .{ .Map = insert_values.old_values },
        .{ .Map = insert_values.new_values },
        .{ .IPv4 = meta.ip_address },
    };

    if (try bulk.addRow(&values)) {
        bulk.flush(self.io, self.stream.?) catch |err| {
            std.debug.print("Error: Flush failed, {}\n", .{err});
            self.processQueryResponse() catch {};
            if (self.last_error) |e| {
                std.debug.print("SERVER EXCEPTION: {s}\n", .{e.message});
            }
            return err;
        };
    }
}

pub fn endOfStream(self: *ChClient) !void {
    try self.ensureStream();

    try ch.packet.writeClientPacketHeader(self.writer.?, .Data);
    try ch.protocol.writeString(self.writer.?, ""); // block name
    try ch.protocol.writeVarInt(self.writer.?, 1); // is_overflows
    try self.writer.?.writeInt(u8, 0, .little);
    try ch.protocol.writeVarInt(self.writer.?, 2); // bucket_num
    try self.writer.?.writeInt(i32, -1, .little);
    try ch.protocol.writeVarInt(self.writer.?, 0); // end block info

    try ch.protocol.writeVarInt(self.writer.?, 0); // num_columns = 0
    try ch.protocol.writeVarInt(self.writer.?, 0); // num_rows = 0
    try self.writer.?.flush();

    try self.processQueryResponse();
}

// Tests
fn setupMockClient(allocator: std.mem.Allocator, io: std.Io) !ChClient {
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
        .current_block = .init(allocator),
        .server_info = null,
        .last_error = null,
        .os_user = "kswa",
    };
}

fn setupFixedReaderWriterMockClient(allocator: std.mem.Allocator, io: std.Io) !ChClient {
    var client = try setupMockClient(allocator, io);

    const buffer = try allocator.alloc(u8, 4096);

    client.reader = try allocator.create(std.Io.Reader);
    client.reader.?.* = std.Io.Reader.fixed(buffer);

    client.writer = try allocator.create(std.Io.Writer);
    client.writer.?.* = std.Io.Writer.fixed(buffer);

    return client;
}

fn teardownFixedReaderWriterMockClient(allocator: std.mem.Allocator, client: *ChClient) void {
    if (client.writer) |w| {
        allocator.free(w.buffer);
        allocator.destroy(w);
    }
    if (client.reader) |r| {
        allocator.destroy(r);
    }
    client.deinit();
}

fn writeMockDataBlock(client: *ChClient) !void {
    try ch.protocol.writeVarInt(client.writer.?, 1);
    try client.writer.?.writeByte(0); // is_overflows

    try ch.protocol.writeVarInt(client.writer.?, 2);
    try client.writer.?.writeInt(i32, 0, .little); // bucket_num

    try ch.protocol.writeVarInt(client.writer.?, 0);

    const num_columns = 10;
    const num_rows = 26;

    try ch.protocol.writeVarInt(client.writer.?, num_columns);
    try ch.protocol.writeVarInt(client.writer.?, num_rows);

    try ch.protocol.writeString(client.writer.?, column_definition[0].name);
    try ch.protocol.writeString(client.writer.?, column_definition[0].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[1].name);
    try ch.protocol.writeString(client.writer.?, column_definition[1].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[2].name);
    try ch.protocol.writeString(client.writer.?, column_definition[2].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[3].name);
    try ch.protocol.writeString(client.writer.?, column_definition[3].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[4].name);
    try ch.protocol.writeString(client.writer.?, column_definition[4].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[5].name);
    try ch.protocol.writeString(client.writer.?, column_definition[5].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[6].name);
    try ch.protocol.writeString(client.writer.?, column_definition[6].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[7].name);
    try ch.protocol.writeString(client.writer.?, column_definition[7].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[8].name);
    try ch.protocol.writeString(client.writer.?, column_definition[8].type_str);
    try ch.protocol.writeString(client.writer.?, column_definition[9].name);
    try ch.protocol.writeString(client.writer.?, column_definition[9].type_str);
}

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

    var client = ChClient.init(allocator, io, .{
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

    try client.startInsert("INSERT INTO entries FORMAT Native");

    try std.testing.expectEqual(10, client.current_block.columns.len);
}

test "readBlock ensure correct read | non-null current_block" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try writeMockDataBlock(&client);

    try client.readBlock();

    try std.testing.expectEqual(10, client.current_block.columns.len);
    try std.testing.expectEqual(26, client.current_block.rows);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);

    try std.testing.expectEqualStrings(column_definition[0].name, client.current_block.columns[0].name);
    try std.testing.expectEqualStrings(column_definition[0].type_str, client.current_block.columns[0].type_name);
    try std.testing.expectEqualStrings(column_definition[1].name, client.current_block.columns[1].name);
    try std.testing.expectEqualStrings(column_definition[1].type_str, client.current_block.columns[1].type_name);
    try std.testing.expectEqualStrings(column_definition[2].name, client.current_block.columns[2].name);
    try std.testing.expectEqualStrings(column_definition[2].type_str, client.current_block.columns[2].type_name);
    try std.testing.expectEqualStrings(column_definition[3].name, client.current_block.columns[3].name);
    try std.testing.expectEqualStrings(column_definition[3].type_str, client.current_block.columns[3].type_name);
    try std.testing.expectEqualStrings(column_definition[4].name, client.current_block.columns[4].name);
    try std.testing.expectEqualStrings(column_definition[4].type_str, client.current_block.columns[4].type_name);
    try std.testing.expectEqualStrings(column_definition[5].name, client.current_block.columns[5].name);
    try std.testing.expectEqualStrings(column_definition[5].type_str, client.current_block.columns[5].type_name);
    try std.testing.expectEqualStrings(column_definition[6].name, client.current_block.columns[6].name);
    try std.testing.expectEqualStrings(column_definition[6].type_str, client.current_block.columns[6].type_name);
    try std.testing.expectEqualStrings(column_definition[7].name, client.current_block.columns[7].name);
    try std.testing.expectEqualStrings(column_definition[7].type_str, client.current_block.columns[7].type_name);
    try std.testing.expectEqualStrings(column_definition[8].name, client.current_block.columns[8].name);
    try std.testing.expectEqualStrings(column_definition[8].type_str, client.current_block.columns[8].type_name);
    try std.testing.expectEqualStrings(column_definition[9].name, client.current_block.columns[9].name);
    try std.testing.expectEqualStrings(column_definition[9].type_str, client.current_block.columns[9].type_name);
}

test "processQueryResponse ensure correct read | Data" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.Data));

    try writeMockDataBlock(&client);

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.EndOfStream));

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

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.Progress));
    try client.writer.?.writeInt(u64, 32, .little);
    try client.writer.?.writeInt(u64, 512, .little);
    try client.writer.?.writeInt(u64, 128, .little);
    try client.writer.?.writeInt(u64, 64, .little);
    try client.writer.?.writeInt(u64, 256, .little);
    try client.writer.?.writeInt(u64, 4096, .little);

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.EndOfStream));

    try client.processQueryResponse();

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
}

test "processQueryResponse ensure correct read | TableColumns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.TableColumns));
    try ch.protocol.writeString(client.writer.?, "Table name");
    try ch.protocol.writeString(client.writer.?, "Table desc");

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.EndOfStream));

    try client.processQueryResponse();

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
}

test "processQueryResponse ensure correct read | EndOfStream" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.EndOfStream));

    try client.processQueryResponse();

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
}

test "processQueryResponse ensure correct read | Exception" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupFixedReaderWriterMockClient(allocator, io);
    defer teardownFixedReaderWriterMockClient(allocator, &client);

    try ch.protocol.writeVarInt(client.writer.?, @intFromEnum(ch.packet.ServerPacket.Exception));

    const err_code = 7;
    const err_name = "Test error name";
    const err_msg = "This is testing error handling";
    const err_stack = "PLACEHOLDER error stack";

    try client.writer.?.writeInt(u32, err_code, .little);
    try ch.protocol.writeString(client.writer.?, err_name);
    try ch.protocol.writeString(client.writer.?, err_msg);
    try ch.protocol.writeString(client.writer.?, err_stack);

    try client.writer.?.writeByte(0); // has_nested

    var return_error: ?anyerror = null;
    client.processQueryResponse() catch |err| {
        return_error = err;
    };

    try std.testing.expectEqual(0, client.current_block.columns.len);
    try std.testing.expectEqual(client.writer.?.end, client.reader.?.seek);
    try std.testing.expectEqual(@as(ch.ChError, ch.ChError.QueryFailed), return_error.?);

    try std.testing.expect(client.last_error != null);
    try std.testing.expectEqual(ch.ch_error.ErrorCode.ServerError, client.last_error.?.code);
    try std.testing.expectEqualStrings(err_msg, client.last_error.?.message);
    try std.testing.expectEqualStrings(err_stack, client.last_error.?.stack_trace.?);
}

test "writeLog" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var client = ChClient.init(allocator, io, .{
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

    var audit_log = std.ArrayList(types.Transaction).empty;
    defer audit_log.deinit(allocator);
    try audit_log.ensureUnusedCapacity(allocator, 4);

    var rows: std.ArrayList(types.Row) = .empty;
    // deinit through types.Transaction

    try rows.ensureUnusedCapacity(allocator, 4);

    var columns: std.ArrayList(types.ColumnChange) = .empty;
    defer columns.deinit(allocator);

    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 1, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 2, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 3, .columns = columns, });
    rows.appendAssumeCapacity(.{ .table_name = try allocator.dupe(u8, "test.addresses"), .action = 1, .columns = columns, });

    audit_log.appendSliceAssumeCapacity(&[_]types.Transaction{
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

test "parseRow ensure correct output" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var client = try setupMockClient(allocator, io);
    defer client.deinit();

    var columns: std.ArrayList(types.ColumnChange) = .empty;

    try columns.ensureUnusedCapacity(allocator, 6);

    columns.appendAssumeCapacity(.{ .has_changes = false, .old_value = try allocator.dupe(u8, "1"), .new_value = try allocator.dupe(u8, "1"), .column_name = try allocator.dupe(u8, "id"), .is_key = true });
    columns.appendAssumeCapacity(.{ .has_changes = true, .old_value = try allocator.dupe(u8, "1 Apple Park Way"), .new_value = try allocator.dupe(u8, "Googleplex"), .column_name = try allocator.dupe(u8, "address_line_1"), .is_key = false });
    columns.appendAssumeCapacity(.{ .has_changes = false, .old_value = try allocator.dupe(u8, ""), .new_value = try allocator.dupe(u8, ""), .column_name = try allocator.dupe(u8, "address_line_2"), .is_key = false });
    columns.appendAssumeCapacity(.{ .has_changes = true, .old_value = try allocator.dupe(u8, "95014"), .new_value = try allocator.dupe(u8, "94043"), .column_name = try allocator.dupe(u8, "postal_code"), .is_key = false });
    columns.appendAssumeCapacity(.{ .has_changes = true, .old_value = try allocator.dupe(u8, "Cupertino"), .new_value = try allocator.dupe(u8, "Mountain View"), .column_name = try allocator.dupe(u8, "city"), .is_key = false });
    columns.appendAssumeCapacity(.{ .has_changes = false, .old_value = try allocator.dupe(u8, "US"), .new_value = try allocator.dupe(u8, "US"), .column_name = try allocator.dupe(u8, "country"), .is_key = false });

    var rows: std.ArrayList(types.Row) = .empty;
    defer {
        for (rows.items) |*row| row.deinit(allocator);
        rows.deinit(allocator);
    }

    try rows.append(allocator, .{
        .table_name = try allocator.dupe(u8, "test.addresses"),
        .action = 2,
        .columns = columns,
    });

    var insert_values = try InsertValues.init(allocator);
    defer insert_values.deinit();

    try insert_values.parseRow(rows.items[0]);

    try std.testing.expectEqual(3, insert_values.changed_columns.items.len);
    try std.testing.expectEqual(3, insert_values.new_values.count());
    try std.testing.expectEqual(3, insert_values.old_values.count());

    try std.testing.expectEqualStrings("address_line_1", insert_values.changed_columns.items[0].String);
    try std.testing.expectEqualStrings("postal_code", insert_values.changed_columns.items[1].String);
    try std.testing.expectEqualStrings("city", insert_values.changed_columns.items[2].String);

    try std.testing.expectEqualStrings("Googleplex", insert_values.new_values.get("address_line_1").?);
    try std.testing.expectEqualStrings("94043", insert_values.new_values.get("postal_code").?);
    try std.testing.expectEqualStrings("Mountain View", insert_values.new_values.get("city").?);

    try std.testing.expectEqualStrings("1 Apple Park Way", insert_values.old_values.get("address_line_1").?);
    try std.testing.expectEqualStrings("95014", insert_values.old_values.get("postal_code").?);
    try std.testing.expectEqualStrings("Cupertino", insert_values.old_values.get("city").?);

    try std.testing.expectEqual(1, insert_values.primary_keys.count());
    try std.testing.expectEqualStrings("1", insert_values.primary_keys.get("id").?);

    // try std.testing.expectEqualStrings("42", row.user_id);
    // try std.testing.expectEqualStrings("192.168.1.50", row.ip_address);
    // try std.testing.expectEqualStrings("test.addresses", row.table_name);
    // try std.testing.expectEqual(2, row.action);
    // try std.testing.expectEqual(793, row.transaction_id);
    // try std.testing.expectEqual(10, row.event_time);
}

test "insertRow ensure correct insertion" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const user_env_key = "USER";
    const os_user = try std.testing.environ.getAlloc(allocator, user_env_key);
    defer allocator.free(os_user);

    var client = ChClient.init(allocator, io, .{
        .host = "localhost",
        .port = 9000,
        .username = "default",
        .password = "clickhouse",
        .database = "audit_log",
        .application_name = "Ergo test",
    }, os_user);
    defer client.deinit();

    try client.connect();

    var columns = std.ArrayList(ch.bulk_insert.Value).empty;
    defer columns.deinit(allocator);
    try columns.ensureUnusedCapacity(allocator, 3);

    columns.appendAssumeCapacity(.{ .String = "address_line_1" });
    columns.appendAssumeCapacity(.{ .String = "postal_code" });
    columns.appendAssumeCapacity(.{ .String = "city" });

    var primary_keys = std.StringHashMap([]const u8).init(allocator);
    defer primary_keys.deinit();
    try primary_keys.ensureUnusedCapacity(2);

    primary_keys.putAssumeCapacity("id", "1");
    primary_keys.putAssumeCapacity("user_id", "1");

    var new_values = std.StringHashMap([]const u8).init(allocator);
    defer new_values.deinit();
    try new_values.ensureUnusedCapacity(3);

    new_values.putAssumeCapacity("address_line_1", "1 Apple Park Way");
    new_values.putAssumeCapacity("postal_code", "94043");
    new_values.putAssumeCapacity("city", "Cupertino");

    var old_values = std.StringHashMap([]const u8).init(allocator);
    defer old_values.deinit();
    try old_values.ensureUnusedCapacity(3);

    old_values.putAssumeCapacity("address_line_1", "Googleplex");
    old_values.putAssumeCapacity("postal_code", "95014");
    old_values.putAssumeCapacity("city", "Mountain View");

    var rows: std.ArrayList(types.Row) = .empty;
    defer {
        for (rows.items) |*row| allocator.free(row.table_name);
        rows.deinit(allocator);
    }

    try rows.append(allocator, .{
            .table_name = try allocator.dupe(u8, "test.addresses"),
            .action = 2,
            .columns = undefined,
    });

    const values = InsertValues{
        .allocator = allocator,
        .changed_columns = columns,
        .primary_keys = primary_keys,
        .new_values = new_values,
        .old_values = old_values,
    };
    const row: types.Transaction = .{
        .meta = .{
            .event_time = Io.Timestamp.fromNanoseconds(10000),
            .transaction_id = 793,
            .user_id = try allocator.dupe(u8, "42"),
            .ip_address = try allocator.dupe(u8, "192.168.1.50"),
        },
        .rows = rows,
    };

    defer {
        allocator.free(row.meta.user_id);
        allocator.free(row.meta.ip_address);
    }

    var bulk: ch.BulkInsert = try .init(allocator, "entries", &column_definition, 1000);
    defer bulk.deinit();

    client.startInsert("INSERT INTO entries FORMAT Native") catch |err| {
        if (err == error.QueryFailed) {
            std.debug.print("Error: Query failed, {s}\n", .{client.last_error.?.message});
        }
        return err;
    };

    try client.insertRow(&bulk, rows.items[0].table_name, rows.items[0].action, row.meta, values);
    bulk.flush(io, client.stream.?) catch |err| {
        std.debug.print("Error: Flush failed, {}\n", .{err});
        client.processQueryResponse() catch {};
        if (client.last_error) |e| {
            std.debug.print("SERVER EXCEPTION: {s}\n", .{e.message});
        }
        return err;
    };

    client.endOfStream() catch |err| {
        std.debug.print("Error: Close failed, {}\n", .{err});
        if (client.last_error) |e| {
            std.debug.print("SERVER EXCEPTION: {s}\n", .{e.message});
        }
        return err;
    };
}

