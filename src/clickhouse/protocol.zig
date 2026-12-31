const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const posix = std.posix;

const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;

const assert = std.debug.assert;

const zity = @import("zity");
const protocol = @import("protocol.zig");

const CompressedData = @import("CompressedData.zig");
const Column = @import("Column.zig");
const Reader = @import("Reader.zig");
const Writer = @import("Writer.zig");
const ServerError = @import("ServerError.zig");

pub const CLIENT_VERSION_MAJOR: u64 = 1;
pub const CLIENT_VERSION_MINOR: u64 = 0;
pub const CLIENT_VERSION_PATCH: u64 = 0;

pub const PROTOCOL_VERSION: u64 = 54449;

pub const ServerPacket = enum(u64) {
    Hello = 0,
    Data = 1,
    Exception = 2,
    Progress = 3,
    Pong = 4,
    EndOfStream = 5,
    ProfileInfo = 6,
    Totals = 7,
    Extremes = 8,
    TablesStatusResponse = 9,
    Log = 10,
    TableColumns = 11,
    PartUUIDs = 12,
    ReadTaskRequest = 13,
    ProfileEvents = 14,
    MergeTreeAllRangesAnnouncement = 15,
    MergeTreeReadTaskRequest = 16,
};

pub const ClientPacket = enum(u64) {
    Hello = 0,
    Query = 1,
    Data = 2,
    Cancel = 3,
    Ping = 4,
    TablesStatusRequest = 5,
    KeepAlive = 6,
    Scalar = 7,
    IgnoredPartUUIDs = 8,
    ReadTaskResponse = 9,
    MergeTreeReadTaskResponse = 10,
    SSHChallengeRequest = 11,
    SSHChallengeResponse = 12,
    QueryPlan = 13,
};

pub const ClientHello = struct {
    pub const Error = Writer.Error;

    pub fn write(
        writer: *Writer,
        username: []const u8,
        password: []const u8,
        database: []const u8,
        application_name: []const u8,
    ) Error!void {
        try writer.writeVarInt(@backingInt(protocol.ClientPacket.Hello));

        try writer.writeString(application_name);
        try writer.writeVarInt(CLIENT_VERSION_MAJOR);
        try writer.writeVarInt(CLIENT_VERSION_MINOR);
        try writer.writeVarInt(PROTOCOL_VERSION);

        try writer.writeInt(u8, @as(u8, @truncate(database.len)), .little);
        try writer.writeAll(database);

        try writer.writeInt(u8, @as(u8, @truncate(username.len)), .little);
        try writer.writeAll(username);

        try writer.writeInt(u8, @as(u8, @truncate(password.len)), .little);
        try writer.writeAll(password);

        try writer.flush();
    }
};

pub const ClientInfo = struct {
    pub const Error = Writer.Error || posix.GetHostNameError;

    pub fn write(
        writer: *Writer,
        query_id: []const u8,
        initial_user: []const u8,
        initial_address: []const u8,
        initial_timestamp: i64,
        os_user: []const u8,
        application_name: []const u8
    ) Error!void {
        var hostname_buf: [posix.HOST_NAME_MAX]u8 = undefined;
        const hostname = try posix.gethostname(&hostname_buf);

        try writer.writeInt(u8, 1, .little); // query_kind marker = 1 (init)
        try writer.writeString(initial_user);
        try writer.writeString(query_id);
        try writer.writeString(initial_address);
        try writer.writeInt(i64, initial_timestamp, .little);

        try writer.writeInt(u8, 1, .little); // query_interface = 1 (TCP)

        try writer.writeString(os_user);
        try writer.writeString(hostname);
        try writer.writeString(application_name);
        try writer.writeVarInt(CLIENT_VERSION_MAJOR);
        try writer.writeVarInt(CLIENT_VERSION_MINOR);
        try writer.writeVarInt(PROTOCOL_VERSION);
        try writer.writeString(""); // quota_key
        try writer.writeVarInt(0); // distributed_depth
        try writer.writeVarInt(CLIENT_VERSION_PATCH);
        try writer.writeInt(u8, 0, .little); // open_telemetry = off
        // Don't flush, data will be written after this.
    }
};

pub const ServerInfo = struct {
    name: []const u8,
    major_version: u64,
    minor_version: u64,
    revision: u64,
    timezone: []const u8,
    display_name: []const u8,
    version_patch: u64,

    pub const Error = error{
    InvalidServerPacket,
    } || Reader.Error || Allocator.Error;

    pub fn take(allocator: Allocator, reader: *Reader) Error!@This() {
        const server_packet = try reader.takeVarInt();

        switch (@as(ServerPacket, @fromBackingInt(server_packet))) {
            .Hello => {},
            .Exception => {
                const err = try protocol.Exception.take(allocator, reader);
                defer allocator.destroy(err);

                err.log();

                return Error.InvalidServerPacket;
            },
            else => return Error.InvalidServerPacket,
        }

        const name = try allocator.dupe(u8, try reader.takeString());

        const major_version = try reader.takeVarInt();
        const minor_version = try reader.takeVarInt();
        const revision = try reader.takeVarInt();

        const tz = try allocator.dupe(u8, try reader.takeString());

        const display = try allocator.dupe(u8, try reader.takeString());

        const version_patch = try reader.takeVarInt();

        return .{
            .name = name,
            .major_version = major_version,
            .minor_version = minor_version,
            .revision = revision,
            .timezone = tz,
            .display_name = display,
            .version_patch = version_patch,
        };
    }

    pub fn deinit(self: *ServerInfo, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.timezone);
        allocator.free(self.display_name);
    }
};

pub const Data = struct {
    body: []const u8,

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        allocator.free(self.body);
    }

    pub const SerializeError = Writer.Error || Allocator.Error;

    pub fn serialize(allocator: Allocator, columns: []const Column, row_count: usize) SerializeError!@This() {
        var arr = ArrayList(u8).empty;
        var aw = Io.Writer.Allocating.fromArrayList(allocator, &arr);
        defer aw.deinit();

        var writer = Writer.init(&aw.writer);

        try writer.writeVarInt(1); // field: is_overflows
        try writer.writeInt(u8, 0, .little);
        try writer.writeVarInt(2); // field: bucket_num
        try writer.writeInt(i32, -1, .little);
        try writer.writeVarInt(0); // end of BlockInfo

        if (row_count == 0) {
            // 2. Columns and rows
            try writer.writeVarInt(0); // num_columns = 0
            try writer.writeVarInt(0); // num_rows = 0
        } 
        else {
            // 2. Columns and rows
            try writer.writeVarInt(columns.len); // columns
            try writer.writeVarInt(row_count); // rows

            // 3. For each column
            for (columns) |col| {
                try writer.writeString(col.name);
                try writer.writeString(col.type_name);

                switch (col.type) {
                    .LowCardinality => {
                        try writer.writeInt(u64, 1, .little);
                        try writer.writeInt(u64, @intCast(0x0601), .little);

                        try writer.writeInt(u64, col.lc_keys.count() + 1, .little);
                        try writer.writeString("");

                        for (col.lc_keys.keys()) |key| {
                            try writer.writeString(key);
                        }

                        try writer.writeInt(u64, row_count, .little);
                    },
                    .Array => {
                        try writer.writeAll(col.array_offset.items);
                    },
                    .Map => {
                        try writer.writeAll(col.array_offset.items);
                        try writer.writeAll(col.map_keys.items);
                    },
                    else => {}
                }
                try writer.writeAll(col.data.items);
            }
        }

        return .{
            .body = try aw.toOwnedSlice()
        };
    }

    pub const WriteError = Allocator.Error || Writer.Error || CompressedData.CompressError;

    pub fn write(self: @This(), allocator: Allocator, writer: *Writer, compression_method: CompressedData.CompressionMethod) WriteError!void {
        switch (compression_method) {
            .None => try writer.writeAll(self.body),
            .LZ4, .ZSTD => {
                var compressed = try CompressedData.compress(
                allocator,
                self.body,
                compression_method,
            );
                defer compressed.deinit(allocator);

                const message = try allocator.alloc(u8, 9 + compressed.data.len);
                defer allocator.free(message);

                var fixed_writer = Io.Writer.fixed(message);
                var message_writer = Writer.init(&fixed_writer);

                try message_writer.writeByte(@backingInt(compression_method));
                try message_writer.writeInt(u32, @truncate(compressed.data.len + 9), .little); // compressed_size (INCLUDES the 9-byte header)
                try message_writer.writeInt(u32, @truncate(self.body.len), .little); // uncompressed_size
                try message_writer.writeAll(compressed.data);

                const checksum = zity.cityHash128(message);

                try writer.writeInt(u128, checksum, .little); // checksum
                try writer.writeAll(message);
            },
        }
    }

    pub const TakeError = error{
    InvalidFieldId,
    InvalidCompressedSize,
    InvalidChecksum
    } || Reader.Error || Allocator.Error || CompressedData.DecompressError;

    pub fn discard(reader: *Reader, revision: u64) TakeError!void {
        if (revision >= 50264) {
            _ = try reader.discardString(); // table_name
        }

        const checksum = try reader.takeInt(u128, .little);

        // Peek without consuming the header.
        const header = try reader.inner.peek(9);
        const compressed_size = mem.readInt(u32, header[1..5], .little);

        if (compressed_size < 9) return TakeError.InvalidCompressedSize;

        // Includes the method, both sizes, and compressed body.
        const packet = try reader.take(compressed_size);

        const control_checksum = zity.cityHash128(packet);
        if (checksum != control_checksum) return TakeError.InvalidChecksum;

        _ = @as(CompressedData.CompressionMethod, @fromBackingInt(packet[0]));
    }

    pub fn take(allocator: Allocator, reader: *Reader, revision: u64) TakeError!@This() {
        if (revision >= 50264) {
            _ = try reader.takeString(); // table_name
        }

        const checksum = try reader.takeInt(u128, .little);

        // Peek without consuming the header.
        const header = try reader.inner.peek(9);
        const compressed_size = mem.readInt(u32, header[1..5], .little);
        const decompressed_size: usize = mem.readInt(u32, header[5..9], .little);

        if (compressed_size < 9) return TakeError.InvalidCompressedSize;

        // Includes the method, both sizes, and compressed body.
        const packet = try reader.take(compressed_size);

        const control_checksum = zity.cityHash128(packet);
        if (checksum != control_checksum) return TakeError.InvalidChecksum;

        const compression_method: CompressedData.CompressionMethod = @fromBackingInt(packet[0]);

        const message = packet[9 .. @as(usize, compressed_size)];

        switch (compression_method) {
            .None => return .{ .body = try allocator.dupe(u8, message) },
            .LZ4, .ZSTD => { 
                const decompressed = try CompressedData.decompress(
                allocator,
                message,
                decompressed_size,
                compression_method,
            );
                return .{ .body = decompressed.data };
            },
        }
    }

    // todo: finish if needed (KSWA)
    // pub fn deserialize(self: *@This()) Error![]Column {
    //     var fixed_reader = Io.Reader.fixed(self.body);
    //     var reader = Reader.init(&fixed_reader);
    //
    //     _ = try reader.takeVarInt(); // field: is_overflows
    //     _ = try reader.takeInt(u8, .little);
    //     _ = try reader.takeVarInt(); // field: bucket_num
    //     _ = try reader.takeInt(i32, .little);
    //     _ = try reader.takeVarInt(); // end of BlockInfo
    //
    //     const num_columns = try reader.takeVarInt();
    //     const num_rows = try reader.takeVarInt();
    //
    //         // 3. For each column
    //     for (0..num_columns) |_| {
    //         const col_name = try reader.takeString();
    //         const type_name = try reader.takeString();
    //
    //         if (mem.indexOf(u8, type_name, "LowCardinality")) {
    //                 try writer.writeInt(u64, 1, .little);
    //                 try writer.writeInt(u64, @intCast(0x0601), .little);
    //
    //                 try writer.writeInt(u64, col.lc_keys.count() + 1, .little);
    //                 try writer.writeString("");
    //
    //                 for (col.lc_keys.keys()) |key| {
    //                     try writer.writeString(key);
    //                 }
    //
    //                 try writer.writeInt(u64, row_count, .little);
    //         }
    //         else if (mem.indexOf(u8, type_name, "Array")) {
    //                 try writer.writeAll(col.array_offset.items);
    //         }
    //         else if (mem.indexOf(u8, type_name, "Map")) {
    //                 try writer.writeAll(col.array_offset.items);
    //                 try writer.writeAll(col.map_keys.items);
    //         }
    //         try writer.writeAll(col.data.items);
    //     }
    //
    //     return aw.toOwnedSlice();
    // }

};

pub const Progress = struct {
    pub const Error = Reader.Error;
    pub fn discard(reader: *Reader) Error!void {
        _ = try reader.takeVarInt(); // rows
        _ = try reader.takeVarInt(); // bytes
        _ = try reader.takeVarInt(); // total_rows
        _ = try reader.takeVarInt(); // written_rows
        _ = try reader.takeVarInt(); // written_bytes
        _ = try reader.takeVarInt(); // elapsed_ns
    }
};

pub const TableColumns = struct {
    pub const Error = Reader.Error;
    pub fn discard(reader: *Reader) Error!void {
        try reader.discardString();
        try reader.discardString();
    }
};

pub const Log = struct {
    pub const Error = Reader.Error;
    pub fn discard(reader: *Reader) Error!void {
        // table_name - always empty
        const table_name = try reader.takeString();
        assert(std.mem.eql(u8, "", table_name));

        const num_columns = try reader.takeVarInt();
        assert(num_columns == Column.schema.len);

        const num_rows = try reader.takeVarInt();

        var i: u32 = 0;
        while (i < num_rows) : (i += 1) {
            // event_time
            try reader.discardInt(u32);
            // event_time_microseconds
            try reader.discardInt(u32);
            // host_name
            try reader.discardString();
            // query_id
            try reader.discardString();
            // thread_id
            try reader.discardInt(u64);
            // priority
            try reader.discardInt(i8);
            // source
            try reader.discardString();
            // text
            try reader.discardString();
        }
    }
};

pub const ProfileInfo = struct {
    pub const Error = Reader.Error;

    pub fn discard(reader: *Reader, revision: u64) Error!void {
        _ = try reader.takeVarInt();    // rows
        _ = try reader.takeVarInt();    // blocks
        _ = try reader.takeVarInt();    // bytes
        try reader.discard(.limited(1));      // applied_limit
        _ = try reader.takeVarInt();    // rows_before_limit
        try reader.discard(.limited(1));      // obsolete

        if (revision >= 54469) try reader.discard(.limited(1)); // applied_aggregation
        if (revision >= 54469) _ = try reader.takeVarInt(); // rows_before_aggregation
    }
};

pub const ProfileEvents = struct {
    pub const Error = Reader.Error || Data.TakeError;

    pub fn discard(reader: *Reader, revision: u64) Error!void {
        try Data.discard(reader, revision);
    }
};

pub const Exception = struct {
    pub const Error = Reader.Error || ServerError.Error;

    pub fn take(allocator: Allocator, reader: *Reader) Error!*ServerError {
        const err_code = try reader.takeInt(u32, .little);
        _ = try reader.takeString();
        const msg = try reader.takeString();
        const stack = try reader.takeString();

        // todo: handle nested
        _ = try reader.takeByte(); // has_nested

        return try ServerError.init(
        allocator,
        ServerError.Code.fromInt(err_code),
        msg,
        if (stack.len > 0) stack else null,
    );
    }
};

const testing = std.testing;
test "sendHello: ensure correct encoding" {
    const allocator = testing.allocator;

    const username = "default";
    const password = "clickhouse";
    const database = "audit_log";
    const application_name = "Ergo test";

    const buffer = try allocator.alloc(u8, 1024);
    defer allocator.free(buffer);
    
    var fixed_writer = Io.Writer.fixed(buffer);
    var writer = Writer.init(&fixed_writer);

    var fixed_reader = Io.Reader.fixed(buffer);
    var reader = Reader.init(&fixed_reader);

    try ClientHello.write(&writer, username, password, database, application_name);

    const packet_type = try reader.takeVarInt();
    try testing.expectEqual(@backingInt(protocol.ClientPacket.Hello), packet_type);

    const name = try reader.takeString();
    try testing.expectEqualStrings(application_name, name);

    const major_version = try reader.takeVarInt();
    try testing.expectEqual(CLIENT_VERSION_MAJOR, major_version);

    const minor_version = try reader.takeVarInt();
    try testing.expectEqual(CLIENT_VERSION_MINOR, minor_version);

    const protocol_version = try reader.takeVarInt();
    try testing.expectEqual(PROTOCOL_VERSION, protocol_version);

    const config_db_len = try reader.takeInt(u8, .little);
    try testing.expectEqual(database.len, config_db_len);

    const config_db = try reader.take(config_db_len);
    try testing.expectEqualStrings(database, config_db);

    const config_user_len = try reader.takeInt(u8, .little);
    try testing.expectEqual(username.len, config_user_len);

    const config_user = try reader.take(config_user_len);
    try testing.expectEqualStrings(username, config_user);

    const config_pass_len = try reader.takeInt(u8, .little);
    try testing.expectEqual(password.len, config_pass_len);

    const config_pass = try reader.take(config_pass_len);
    try testing.expectEqualStrings(password, config_pass);
}

test "ClientInfo.write: ensure correct encoding" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 1024);
    defer allocator.free(buffer);
    
    var fixed_writer = Io.Writer.fixed(buffer);
    var writer = Writer.init(&fixed_writer);

    var fixed_reader = Io.Reader.fixed(buffer);
    var reader = Reader.init(&fixed_reader);

    const query_id = "test_1234";
    const username = "clickhouse";
    const address = "127.0.0.1";
    const timestamp: i64 = 1234;
    const os_user = "KSWA";
    const application_name = "ergo";

    var hostname_buf: [posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try posix.gethostname(&hostname_buf);

    try ClientInfo.write(
    &writer,
    query_id,
    username,
    address,
    timestamp,
    os_user,
    application_name
    );
    try writer.flush();

    const query_kind = try reader.takeInt(u8, .little);
    try testing.expectEqual(1, query_kind);

    const initial_user = try reader.takeString();
    try testing.expectEqualSlices(u8, username, initial_user);

    const current_query_id = try reader.takeString();
    try testing.expectEqualSlices(u8, query_id, current_query_id);

    const initial_address = try reader.takeString();
    try testing.expectEqualSlices(u8, address, initial_address);

    const initial_timestamp = try reader.takeInt(i64, .little);
    try testing.expectEqual(timestamp, initial_timestamp);

    const query_interface = try reader.takeInt(u8, .little);
    try testing.expectEqual(1, query_interface);

    const current_os_user = try reader.takeString();
    try testing.expectEqualSlices(u8, os_user, current_os_user);

    const current_hostname = try reader.takeString();
    try testing.expectEqualSlices(u8, hostname, current_hostname);

    const current_application_name = try reader.takeString();
    try testing.expectEqualSlices(u8, application_name, current_application_name);

    const client_version_major = try reader.takeVarInt();
    try testing.expectEqual(CLIENT_VERSION_MAJOR, client_version_major);

    const client_version_minor = try reader.takeVarInt();
    try testing.expectEqual(CLIENT_VERSION_MINOR, client_version_minor);

    const protocol_version = try reader.takeVarInt();
    try testing.expectEqual(PROTOCOL_VERSION, protocol_version);

    const quote_key = try reader.takeString();
    try testing.expectEqualSlices(u8, "", quote_key);

    const distributed_depth = try reader.takeVarInt();
    try testing.expectEqual(0, distributed_depth);

    const client_version_patch = try reader.takeVarInt();
    try testing.expectEqual(CLIENT_VERSION_PATCH, client_version_patch);

    const open_telemetry = try reader.takeInt(u8, .little);
    try testing.expectEqual(0, open_telemetry);
}

test "readServerHello: ensure correct decoding" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 1024);
    defer allocator.free(buffer);
    
    var fixed_writer = Io.Writer.fixed(buffer);
    var writer = Writer.init(&fixed_writer);

    var fixed_reader = Io.Reader.fixed(buffer);
    var reader = Reader.init(&fixed_reader);

    const server_name = "Test ch server";
    const major_version: u64 = 1;
    const minor_version: u64 = 6;
    const revision: u64 = 6;

    const tz = "utc";
    const display = "Main";
    const version_patch = 453;

    try writer.writeVarInt(@backingInt(ServerPacket.Hello));
    try writer.writeString(server_name);
    try writer.writeVarInt(major_version);
    try writer.writeVarInt(minor_version);
    try writer.writeVarInt(revision);
    try writer.writeString(tz);
    try writer.writeString(display);
    try writer.writeVarInt(version_patch);

    var server_info = try ServerInfo.take(allocator, &reader);
    defer server_info.deinit(allocator);

    try testing.expectEqual(fixed_writer.end, fixed_reader.seek);
    try testing.expectEqualStrings(server_name, server_info.name);
    try testing.expectEqual(major_version, server_info.major_version);
    try testing.expectEqual(minor_version, server_info.minor_version);
    try testing.expectEqual(revision, server_info.revision);
    try testing.expectEqualStrings(tz, server_info.timezone);
    try testing.expectEqualStrings(display, server_info.display_name);
    try testing.expectEqual(version_patch, server_info.version_patch);
}
