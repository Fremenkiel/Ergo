const std = @import("std");
const mem = std.mem;

const Io = std.Io;
const Allocator = mem.Allocator;
const Reader = Io.Reader;
const Writer = Io.Writer;

const root = @import("root.zig");

const Stream = @import("Stream.zig");

const user_key = "user";
const database_key = "database";
const application_name_key = "application_name";
const replication_key = "replication";
const replication_value = "database";

pub const ServerPacket = enum(u64) {
    XLogData = 0,
    Keepalive = 1,
    CopyDone = 2,
    CommandComplete = 3,
    ReadyForQuery = 4,
};

pub const ClientPacket = enum(u64) {
    StandbyStatusUpdate = 0,
    HotStandbyFeedback = 1,
};

pub const ProtocolError = error{
InvalidData,
InvalidMessageLength,
InvalidBufferLength,
InvalidMessageType,
InvalidStringDelimitor
};

pub const StartupMessage = struct {
    const startup_message_protocol: []const u8 = &[_]u8{ 0, 3, 0, 0 };

    pub const Error = Writer.Error;

    pub fn write(
    writer: *Writer,
    username: []const u8,
    database: []const u8,
    application_name: []const u8,
    startup_parameters: ?std.hash_map.StringHashMap([]const u8)
    ) Error!void {
        var payload_len: u64 = 4 + 1; // len + end zero
        payload_len += startup_message_protocol.len;
        payload_len += user_key.len + username.len + 2;
        payload_len += database_key.len + database.len + 2;
        payload_len += application_name_key.len + application_name.len + 2;
        payload_len += replication_key.len + replication_value.len + 2;

        if (startup_parameters) |parameters| {
            var it = parameters.iterator();
            while (it.next()) |kv| {
                // +2 because both key and value are null-terminated
                payload_len += kv.key_ptr.len + kv.value_ptr.len + 2;
            }
        }

        try writer.writeInt(u32, @intCast(payload_len), .big);
        try writer.writeAll(startup_message_protocol);

        try writer.writeAll(user_key);
        try writer.writeByte(0);
        try writer.writeAll(username);
        try writer.writeByte(0);

        try writer.writeAll(database_key);
        try writer.writeByte(0);
        try writer.writeAll(database);
        try writer.writeByte(0);

        try writer.writeAll(application_name_key);
        try writer.writeByte(0);
        try writer.writeAll(application_name);
        try writer.writeByte(0);

        if (startup_parameters) |parameters| {
            var it = parameters.iterator();
            while (it.next()) |kv| {
                try writer.writeAll(kv.key_ptr.*);
                try writer.writeByte(0);
                try writer.writeAll(kv.value_ptr.*);
                try writer.writeByte(0);
            }
        }

        try writer.writeAll(replication_key);
        try writer.writeByte(0);
        try writer.writeAll(replication_value);
        try writer.writeByte(0);

        try writer.writeByte(0);

        try writer.flush();
    }
};

pub const SASLResponse = struct {
    pub const Error = ProtocolError || Writer.Error;

    pub fn write(writer: *Writer, data: []const u8) Error!void {
        // 4 +   N
        // len + $data
        const payload_len = 4 + data.len;

        const total_length = payload_len + 1;
        if (total_length != @sizeOf(u8) + @sizeOf(u32) + data.len) return Error.InvalidMessageLength;

        if (writer.buffer.len < total_length) return Error.InvalidBufferLength;

        try writer.writeByte('p');
        try writer.writeInt(u32, @intCast(payload_len), .big);
        try writer.writeAll(data);

        try writer.flush();
        }
    };

pub const SASLInitialResponse = struct {
    pub const Error = error{
    InvalidWrite
    } || ProtocolError || Writer.Error;

    pub fn write(writer: *Writer, response: []const u8, mechanism: []const u8) Error!void {
        // 4 +   M          + 1 + 4             + R
        // len + $mechanism + 0 + $response.len + $response
        const payload_len = 9 + mechanism.len + response.len;

        const total_length = payload_len + 1;
        if (total_length != @sizeOf(u8) + @sizeOf(u32) + mechanism.len + @sizeOf(u8) + @sizeOf(u32) + response.len) return Error.InvalidMessageLength;

        if (writer.buffer.len < total_length) return Error.InvalidBufferLength;

        try writer.writeByte('p');
        try writer.writeInt(u32, @intCast(payload_len), .big);
        try writer.writeAll(mechanism);
        try writer.writeByte(0);
        try writer.writeInt(u32, @intCast(response.len), .big);
        try writer.writeAll(response);

        if (writer.buffer[0] != 'p') return Error.InvalidMessageType;

        // -1 for index offset, +1 for the next byte.
        if (writer.buffer[@sizeOf(u8) + @sizeOf(u32) + mechanism.len] != 0) return Error.InvalidStringDelimitor;

        if (writer.end != total_length) return Error.InvalidWrite;

        try writer.flush();
    }
};

pub const Query = struct {
    pub const Error = ProtocolError || Writer.Error;

    pub fn write(writer: *Writer, sql: []const u8) Error!void {
        if (sql.len <= 0) return ProtocolError.InvalidData;

        // 4   + S    + 1
        // len + $sql + 0
        const payload_len = 5 + sql.len;

        // +1 for the type field, 'Q'
        const total_length = payload_len + 1;
        if (total_length != @sizeOf(u8) + @sizeOf(u32) + sql.len + @sizeOf(u8)) return Error.InvalidMessageLength;

        if (writer.buffer.len < total_length) return Error.InvalidBufferLength;

        try writer.writeByte('Q');
        try writer.writeInt(u32, @intCast(payload_len), .big);
        try writer.writeAll(sql);
        try writer.writeByte(0);

        if (writer.buffer[0] != 'Q') return Error.InvalidMessageType;
        if (writer.buffer[@sizeOf(u8) + @sizeOf(u32) + sql.len] != 0) return Error.InvalidStringDelimitor;

        try writer.flush();
    }
};

pub const PasswordMessage = struct {
    pub const Error = ProtocolError || Writer.Error;

    pub fn write(writer: *Writer, password: []const u8) Error!void {
        // +4 since the payload length includes the length itself
        // +1 for null terminated string
        const payload_len = password.len + 5;

        // +1 for the type field, 'p'
        const total_length = payload_len + 1;
        if (total_length != @sizeOf(u8) + @sizeOf(u32) + password.len + @sizeOf(u8)) return Error.InvalidMessageLength;

        if (writer.buffer.len < total_length) return Error.InvalidBufferLength;

        try writer.writeByte('p');
        try writer.writeInt(u32, @intCast(payload_len), .big);
        try writer.writeAll(password);
        try writer.writeByte(0);

        if (writer.buffer[0] != 'p') return Error.InvalidMessageType;
        if (writer.buffer[@sizeOf(u8) + @sizeOf(u32) + password.len] != 0) return Error.InvalidStringDelimitor;

        try writer.flush();
    }
};

pub const CopyDone = struct {
    pub const Error = Writer.Error;

    pub fn write(writer: *Writer) Error!void {
        var len_buf: [4]u8 = undefined;
        mem.writeInt(i32, &len_buf, 4, .big);

        try writer.writeAll("c");
        try writer.writeAll(&len_buf);
        try writer.flush();
    }
};

pub const StartReplication = struct {
    pub const Error = Stream.WriteAllError;

    const query_start = "START_REPLICATION SLOT ";
    const qurey_mid = " LOGICAL 0/0 (proto_version '1', publication_names '";
    const query_end = "', messages 'true');";

    pub fn write(writer: *Writer, wal: []const u8, publication: []const u8) Error!void {
        const msg_len: u32 = @as(u32, @intCast(query_start.len + wal.len + qurey_mid.len + publication.len + query_end.len)) + 4 + 1;

        try writer.writeByte('Q');
        try writer.writeInt(u32, msg_len, .big);
        try writer.writeAll(query_start);
        try writer.writeAll(wal);
        try writer.writeAll(qurey_mid);
        try writer.writeAll(publication);
        try writer.writeAll(query_end);
        try writer.writeByte(0);

        try writer.flush();
    }
};

pub const EndReplication = struct {
    pub const Error = Writer.Error;

    const query_start = "DROP_REPLICATION SLOT ";
    const query_end = ";";

    pub fn write(writer: *Writer, wal: []const u8) Error!void {

        const msg_len: u32 = @as(u32, @intCast(query_start.len + wal.len + query_end.len)) + 4 + 1;

        try writer.writeByte('Q');
        try writer.writeInt(u32, msg_len, .big);
        try writer.writeAll(query_start);
        try writer.writeAll(wal);
        try writer.writeAll(query_end);
        try writer.writeByte(0);

        try writer.flush();
    }
};

pub const StandbyStatusUpdate = struct {
    pub const Error = Writer.Error;

    pub fn write(writer: *Writer, last_lsn: u64, server_timestamp: i64) Error!void {
        try writer.writeByte('d');
        try writer.writeInt(u32, 34 + 4, .big);

        try writer.writeByte('r');
        try writer.writeInt(u64, last_lsn, .big); // received
        try writer.writeInt(u64, last_lsn, .big); // flushed
        try writer.writeInt(u64, last_lsn, .big); // applied

        // Echo the server's timestamp to avoid needing OS clock functions
        try writer.writeInt(i64, server_timestamp, .big);
        try writer.writeByte(0); // reply requested
        
        try writer.flush();
    }
};

pub const CommandComplete = struct {
    pub const ParseError = error{
    InvalidAffectedCount
    } || ProtocolError;

    pub fn parse(data: []const u8) ParseError!?i64 {
        if (data.len <= 0) return ParseError.InvalidData;

        if (data[data.len - 1] != 0) return ParseError.InvalidStringDelimitor;

        const buf = data[0 .. data.len - 1];

        const end = buf.len - 1;
        var i: usize = end;
        while (i >= 0) : (i -= 1) {
            const b = buf[i];
            if (b < '0' or b > '9') {
                break;
            }
        }

        if (i == end) {
            return null;
        }

        return std.fmt.parseInt(i64, buf[(i + 1)..], 10) catch ParseError.InvalidAffectedCount;
    }
};

pub const AuthenticationRequest = union(enum) {
    ok: void,
    password: void,
    md5: []const u8,
    sasl: SASL,

    pub const SASL = struct {
        scram_sha_256: bool = false,
        scram_sha_256_plus: bool = false,
    };

    pub const ParseError = error{
    AuthNotSupported
    } || ProtocolError || Reader.Error || ReadOptionalStringError;

    pub fn parse(data: []const u8) ParseError!AuthenticationRequest {
        if (data.len < 4) return ParseError.InvalidData;

        var reader = Reader.fixed(data);

        const code = try reader.takeInt(u32, .big);
        switch (code) {
            0 => return .{ .ok = {} }, // authentication ok
            3 => return .{ .password = {} }, // authentication requires a plain-text password
            5 => {
                // 4           + 4 + 4
                // payload_len + 5 + $salt
                if (data.len != 8) return ParseError.InvalidData;
                const md5 = try reader.take(data.len - reader.seek);

                if (@sizeOf(@TypeOf(code)) + md5.len != data.len) return ParseError.InvalidMessageLength;

                return .{ .md5 = md5 };
            },
            10 => {
                var sasl = SASL{};

                if (@sizeOf(@TypeOf(code)) - reader.seek != 0) return ParseError.InvalidMessageLength;

                while (try readOptionalString(&reader)) |auth_mechanism| {
                    if (std.ascii.eqlIgnoreCase(auth_mechanism, "SCRAM-SHA-256")) {
                        sasl.scram_sha_256 = true;
                    } else if (std.ascii.eqlIgnoreCase(auth_mechanism, "SCRAM-SHA-256-PLUS")) {
                        sasl.scram_sha_256_plus = true;
                    }
                }
                return .{ .sasl = sasl };
            },
            else => return ParseError.AuthNotSupported,
        }
    }
};

pub const AuthenticationSASLFinal = struct {
    pub const ParseError = error{
    InvalidResponseCode
    } || ProtocolError;

    pub fn parse(data: []const u8) ParseError![]const u8 {
        if (data.len <= 4) return ParseError.InvalidData;

        const code = std.mem.readInt(u32, data[0..4][0..4], .big);

        if (code != 12) return ParseError.InvalidResponseCode;

        const msg = data[4..];

        if (@sizeOf(@TypeOf(code)) + msg.len != data.len) return ParseError.InvalidMessageLength;

        return msg;
    }
};

pub const AuthenticationSASLContinue = struct {
    pub const ParseError = error{
    InvalidResponseCode
    } || ProtocolError;

    pub fn parse(data: []const u8) ParseError![]const u8 {
        if (data.len <= 4) return ParseError.InvalidData;

        const code = std.mem.readInt(u32, data[0..4][0..4], .big);

        if (code != 11) return ParseError.InvalidResponseCode;

        const msg = data[4..];

        if (@sizeOf(@TypeOf(code)) + msg.len != data.len) return ParseError.InvalidMessageLength;

        return msg;
    }
};

pub const ReadOptionalStringError = ProtocolError;

fn readOptionalString(reader: *Reader) ReadOptionalStringError!?[]const u8 {
    if (reader.bufferedLen() == 0) return null;

    const value = reader.takeDelimiter(0) catch {
        return null;
    };

    if (value != null and value.?.len > reader.end) return ReadOptionalStringError.InvalidData;

    return value;
}

const testing = std.testing;

test "StartupMessage: write" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try StartupMessage.write(
    &writer, 
    "james", 
    "doe", 
    "Ergo test", 
    null
    );

    var reader = Reader.fixed(writer.buffered());

    const startup_protocol_length = try reader.takeInt(u32, .big);
    const startup_protocol_version = try reader.takeInt(u32, .big);
    const startup_user_key = try reader.takeDelimiter(0);
    const startup_user_value = try reader.takeDelimiter(0);
    const startup_database_key = try reader.takeDelimiter(0);
    const startup_database_value = try reader.takeDelimiter(0);
    const startup_application_name_key = try reader.takeDelimiter(0);
    const startup_application_name_value = try reader.takeDelimiter(0);
    const replication_key_value = try reader.takeDelimiter(0);
    const replication_value_value = try reader.takeDelimiter(0);

    try testing.expectEqual(81, startup_protocol_length);
    try testing.expectEqual(196608, startup_protocol_version);
    try testing.expectEqualStrings(user_key, startup_user_key.?);
    try testing.expectEqualStrings("james", startup_user_value.?);
    try testing.expectEqualStrings(database_key, startup_database_key.?);
    try testing.expectEqualStrings("doe", startup_database_value.?);
    try testing.expectEqualStrings(application_name_key, startup_application_name_key.?);
    try testing.expectEqualStrings("Ergo test", startup_application_name_value.?);
    try testing.expectEqualStrings(replication_key, replication_key_value.?);
    try testing.expectEqualStrings(replication_value, replication_value_value.?);
    try testing.expectEqualSlices(u8, &.{0}, try reader.take(1));
    try testing.expectError(Reader.Error.EndOfStream, reader.take(1));
}

test "SASLResponse: write" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try SASLResponse.write(&writer, "the response");

    var reader = Reader.fixed(writer.buffered());

    const message_type = try reader.takeByte();
    const payload_len = try reader.takeInt(u32, .big);
    const payload = try reader.take(@as(usize, @intCast(payload_len)) - @sizeOf(@TypeOf(payload_len)));

    try testing.expectEqual('p', message_type);
    try testing.expectEqual(16, payload_len);
    try testing.expectEqualStrings("the response", payload);
    try testing.expectError(Reader.Error.EndOfStream, reader.takeByte());
}

test "SASLInitialResponse: write" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try SASLInitialResponse.write(&writer, "a sasl response", "SCRAM-SHA-256");

    var reader = Reader.fixed(writer.buffered());

    const message_type = try reader.takeByte();
    const payload_len = try reader.takeInt(u32, .big);
    const mechanism = try reader.takeDelimiter(0);
    const response_len = try reader.takeInt(u32, .big);
    const response = try reader.take(response_len);

    try testing.expectEqual('p', message_type);
    try testing.expectEqual(37, payload_len);
    try testing.expectEqualStrings("SCRAM-SHA-256", mechanism.?);
    try testing.expectEqual(15, response_len);
    try testing.expectEqualStrings("a sasl response", response);
    try testing.expectError(Reader.Error.EndOfStream, reader.takeByte());

    try testing.expectEqual(@sizeOf(@TypeOf(payload_len)) + mechanism.?.len + @sizeOf(u8) + @sizeOf(@TypeOf(response_len)) + response.len, payload_len);
}

test "Query: write" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try Query.write(&writer, "select 1");

    var reader = Reader.fixed(writer.buffered());

    const message_type = try reader.takeByte();
    const payload_len = try reader.takeInt(u32, .big);
    const query = try reader.takeDelimiter(0);

    try testing.expectEqual('Q', message_type);
    try testing.expectEqual(13, payload_len);
    try testing.expectEqualStrings("select 1", query.?);
    try testing.expectError(Reader.Error.EndOfStream, reader.takeByte());
}

test "PasswordMessage: write" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try PasswordMessage.write(&writer, "gh@nim@");

    var reader = Reader.fixed(writer.buffered());

    const message_type = try reader.takeByte();
    const payload_len = try reader.takeInt(u32, .big);
    const password = try reader.takeDelimiter(0);

    try testing.expectEqual('p', message_type);
    try testing.expectEqual(12, payload_len);
    try testing.expectEqualStrings("gh@nim@", password.?);
    try testing.expectError(Reader.Error.EndOfStream, reader.takeByte());
}

test "CommandComplete: parse" {
    const allocator = testing.allocator;
    {
        // not a string (not null terminated)
        try testing.expectError(ProtocolError.InvalidStringDelimitor, CommandComplete.parse("123"));
    }

    {
        // success
        const buf = try allocator.alloc(u8,  12);
        defer allocator.free(buf);

        var writer = Writer.fixed(buf);

        try writer.writeAll("CREATE ROLE");
        try writer.writeByte(0);

        try testing.expectEqual(null, try CommandComplete.parse(buf));
    }
}

test "CommandComplete: rowsAffected" {
    const allocator = testing.allocator;

    const buf = try allocator.alloc(u8,  512);
    defer allocator.free(buf);

    var writer = Writer.fixed(buf);

    {
        try testing.expectError(ProtocolError.InvalidData, CommandComplete.parse(buf[0 .. writer.end]));
    }

    writer.end = 0;

    {
        try writer.writeAll("DROP ROLE");

        try testing.expectError(ProtocolError.InvalidStringDelimitor, CommandComplete.parse(buf[0 .. writer.end]));
    }

    {

        try writer.writeAll("DROP ROLE");
        try writer.writeByte(0);

        try testing.expectEqual(null, try CommandComplete.parse(buf[0 .. writer.end]));
    }

    writer.end = 0;

    {
        try writer.writeAll("INSERT 392 1");
        try writer.writeByte(0);

        try testing.expectEqual(1, try CommandComplete.parse(buf[0 .. writer.end]));
    }

    writer.end = 0;

    {
        try writer.writeAll("DELETE 9392");
        try writer.writeByte(0);

        try testing.expectEqual(9392, try CommandComplete.parse(buf[0 .. writer.end]));
    }
}

test "AuthenticationRequest: invalid" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    {
        // empty
        try testing.expectError(ProtocolError.InvalidData, AuthenticationRequest.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // less than minimum length
        try writer.writeAll("123");
        try testing.expectError(ProtocolError.InvalidData, AuthenticationRequest.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // unknown auth type
        try writer.writeInt(u32, 99, .big);
        try testing.expectError(error.AuthNotSupported, AuthenticationRequest.parse(buffer[0 .. writer.end]));
    }
}

test "AuthenticationRequest: ok" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try writer.writeInt(u32, 0, .big);
    const request = try AuthenticationRequest.parse(buffer[0 .. writer.end]);
    try testing.expectEqual({}, request.ok);
}

test "AuthenticationRequest: password" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try writer.writeInt(u32, 3, .big);
    const request = try AuthenticationRequest.parse(buffer[0 .. writer.end]);
    try testing.expectEqual({}, request.password);
}

test "AuthenticationRequest: md5" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    {
        try writer.writeInt(u32, 5, .big);
        try writer.writeAll("s@L");
        try testing.expectError(ProtocolError.InvalidData, AuthenticationRequest.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        try writer.writeInt(u32, 5, .big);
        try writer.writeAll("s@Lt");
        const request = try AuthenticationRequest.parse(buffer[0 .. writer.end]);
        try testing.expectEqualStrings("s@Lt", request.md5);
    }

}

test "AuthenticationRequest: sasl with 1 mechanism" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    {
        try writer.writeInt(u32, 10, .big);
        try writer.writeAll("SCRAM-SHA-256");
        try writer.writeByte(0);

        const request = try AuthenticationRequest.parse(buffer[0 .. writer.end]);
        try testing.expectEqual(true, request.sasl.scram_sha_256);
        try testing.expectEqual(false, request.sasl.scram_sha_256_plus);
    }

    writer.end = 0;

    {
        try writer.writeInt(u32, 10, .big);
        try writer.writeAll("SCRAM-SHA-256-PLUS");
        try writer.writeByte(0);

        const request = try AuthenticationRequest.parse(buffer[0 .. writer.end]);
        try testing.expectEqual(false, request.sasl.scram_sha_256);
        try testing.expectEqual(true, request.sasl.scram_sha_256_plus);
    }
}

test "AuthenticationRequest: sasl with multiple including unknown" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    try writer.writeInt(u32, 10, .big);
    try writer.writeAll("SCRAM-SHA-256-PLUS");
    try writer.writeByte(0);
    try writer.writeAll("SCRAM-SHA-256");
    try writer.writeByte(0);
    try writer.writeAll("SCRAM-MD5");
    try writer.writeByte(0);

    const request = try AuthenticationRequest.parse(buffer[0 .. writer.end]);
    try testing.expectEqual(true, request.sasl.scram_sha_256);
    try testing.expectEqual(true, request.sasl.scram_sha_256_plus);
}

test "AuthenticationSASLFinal: parse" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    {
        // too short
        try testing.expectError(ProtocolError.InvalidData, AuthenticationSASLFinal.parse(buffer[0 .. writer.end]));

        try writer.writeAll("123");
        try testing.expectError(ProtocolError.InvalidData, AuthenticationSASLFinal.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // wrong special sasl type
        try writer.writeInt(u32, 13, .big);
        try testing.expectError(ProtocolError.InvalidData, AuthenticationSASLFinal.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // wrong special sasl type
        try writer.writeAll("13425");
        try testing.expectError(AuthenticationSASLFinal.ParseError.InvalidResponseCode, AuthenticationSASLFinal.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // success
        try writer.writeInt(u32, 12, .big);
        try writer.writeAll("some server data");

        const final = try AuthenticationSASLFinal.parse(buffer[0 .. writer.end]);
        try testing.expectEqualStrings("some server data", final);
    }
}

test "AuthenticationSASLContinue: parse" {
    const allocator = testing.allocator;

    const buffer = try allocator.alloc(u8, 512);
    defer allocator.free(buffer);

    var writer = Writer.fixed(buffer);

    {
        // too short
        try testing.expectError(ProtocolError.InvalidData, AuthenticationSASLContinue.parse(buffer[0 .. writer.end]));

        try writer.writeAll("123");
        try testing.expectError(ProtocolError.InvalidData, AuthenticationSASLContinue.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // wrong special sasl type
        try writer.writeInt(u32, 12, .big);
        try testing.expectError(ProtocolError.InvalidData, AuthenticationSASLContinue.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // wrong special sasl type
        try writer.writeInt(u32, 1234, .big);
        try testing.expectError(ProtocolError.InvalidData, AuthenticationSASLContinue.parse(buffer[0 .. writer.end]));
    }

    writer.end = 0;

    {
        // success
        try writer.writeInt(u32, 11, .big);
        try writer.writeAll("r=a-nounce,s=the-S@lt,i=4096");

        const c = try AuthenticationSASLContinue.parse(buffer[0 .. writer.end]);
        try testing.expectEqualStrings("r=a-nounce,s=the-S@lt,i=4096", c);
    }
}

