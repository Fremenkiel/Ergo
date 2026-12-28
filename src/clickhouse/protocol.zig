const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;

const packet = @import("packet.zig");

const Reader = @import("Reader.zig");
const Writer = @import("Writer.zig");
const ServerError = @import("ServerError.zig");
const ServerPacket = packet.ServerPacket;

pub const CLIENT_VERSION_MAJOR: u64 = 1;
pub const CLIENT_VERSION_MINOR: u64 = 0;
pub const CLIENT_VERSION_PATCH: u64 = 0;

pub const PROTOCOL_VERSION: u64 = 54449;

pub const ClientHello = struct {
    pub const Error = Writer.Error;

    pub fn write(
        writer: *Writer,
        username: []const u8,
        password: []const u8,
        database: []const u8,
        application_name: []const u8,
    ) Error!void {
        try writer.writeVarInt(@backingInt(packet.ClientPacket.Hello));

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

    pub fn read(allocator: Allocator, reader: *Reader) Error!@This() {
        const server_packet = try reader.takeVarInt();

        switch (@as(ServerPacket, @fromBackingInt(server_packet))) {
            .Hello => {},
            .Exception => {
                const err = try packet.Exception.read(allocator, reader);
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

pub const EmptyBlock = struct {
    pub const Error = Writer.Error;

    pub fn Write(writer: *Writer) Error!void {
        try writer.writeVarInt(1); // field: is_overflows
        try writer.writeInt(u8, 0, .little); // is_overflows
        try writer.writeVarInt(2); // field: bucket_num
        try writer.writeInt(i32, -1, .little); // bucket_num
        try writer.writeVarInt(0); // END

        try writer.writeVarInt(0); // columns = 0
        try writer.writeVarInt(0); // rows = 0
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
    try testing.expectEqual(@backingInt(packet.ClientPacket.Hello), packet_type);

    const name = try reader.takeString();
    try testing.expectEqualStrings(application_name, name);

    const major_version = try reader.takeVarInt();
    try testing.expectEqual(CLIENT_VERSION_MAJOR, major_version);

    const minor_version = try reader.takeVarInt();
    try testing.expectEqual(CLIENT_VERSION_MINOR, minor_version);

    const protocol = try reader.takeVarInt();
    try testing.expectEqual(PROTOCOL_VERSION, protocol);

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

    var server_info = try ServerInfo.read(allocator, &reader);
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
