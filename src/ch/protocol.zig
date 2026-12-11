const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const compression = @import("compression.zig");
const packet = @import("packet.zig");

const Reader = @import("Reader.zig");
const Writer = @import("Writer.zig");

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
        try writer.writeVarInt(@intFromEnum(packet.ClientPacket.Hello));

        try writer.writeString(writer, application_name);
        try writer.writeVarInt(writer, CLIENT_VERSION_MAJOR);
        try writer.writeVarInt(writer, CLIENT_VERSION_MINOR);
        try writer.writeVarInt(writer, PROTOCOL_VERSION);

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
    pub const Error = Writer.Error;

    pub fn write(writer: *Writer, query_id: []const u8, initial_user: []const u8, initial_address: []const u8, initial_timestamp: i64, os_user: []const u8, application_name: []const u8) Error!void {
        var hostname_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        const hostname = try std.posix.gethostname(&hostname_buf);

        try writer.writeInt(u8, 1, .little); // query_kind marker = 1 (init)
        try writer.writeString(writer, initial_user);
        try writer.writeString(writer, query_id);
        try writer.writeString(writer, initial_address);
        try writer.writeInt(i64, initial_timestamp, .little);

        try writer.writeInt(u8, 1, .little); // query_interface = 1 (TCP)

        try writer.writeString(writer, os_user);
        try writer.writeString(writer, hostname);
        try writer.writeString(writer, application_name);
        try writer.writeVarInt(writer, CLIENT_VERSION_MAJOR);
        try writer.writeVarInt(writer, CLIENT_VERSION_MINOR);
        try writer.writeVarInt(writer, PROTOCOL_VERSION);
        try writer.writeString(writer, ""); // quota_key
        try writer.writeVarInt(writer, 0); // distributed_depth
        try writer.writeVarInt(writer, CLIENT_VERSION_PATCH);
        try writer.writeInt(u8, 0, .little); // open_telemetry = off
        // todo: flush? (KSWA)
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
    } || Reader.Error;

    pub fn read(allocator: Allocator, reader: *Reader) Error!@This() {
        const server_packet = try reader.readVarInt(reader);

        if (server_packet != @intFromEnum(packet.ServerPacket.Hello)) {
            return Error.InvalidServerPacket;
        }

        const name = try allocator.dupe(u8, try reader.readString());

        const major_version = try reader.readVarInt(reader);
        const minor_version = try reader.readVarInt(reader);
        const revision = try reader.readVarInt(reader);

        const tz = try allocator.dupe(u8, try reader.readString(reader));

        const display = try allocator.dupe(u8, try reader.readString(reader));

        const version_patch = try reader.readVarInt(reader);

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

    const packet_type = try reader.readVarInt();
    try testing.expectEqual(@intFromEnum(packet.ClientPacket.Hello), packet_type);

    const name = try reader.readString();
    try testing.expectEqualStrings(application_name, name);

    const major_version = try reader.readVarInt();
    try testing.expectEqual(CLIENT_VERSION_MAJOR, major_version);

    const minor_version = try reader.readVarInt();
    try testing.expectEqual(CLIENT_VERSION_MINOR, minor_version);

    const protocol = try reader.readVarInt();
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
    // todo: add test (KSWA)
    try testing.expect(false);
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

    try writer.writeVarInt(@intFromEnum(packet.ServerPacket.Hello));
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
