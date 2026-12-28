const std = @import("std");
const mem = std.mem;

const Allocator = mem.Allocator;

const assert = std.debug.assert;

const zity = @import("zity");
const Reader = @import("Reader.zig");
const ServerError = @import("ServerError.zig");
const Writer = @import("Writer.zig");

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

pub const Data = struct {
    pub const Error = error{
    InvalidFieldId,
    InvalidCompressedSize,
    InvalidChecksum
    } || Reader.Error;

    pub fn take(reader: *Reader, revision: u64) Error!void {
        if (revision >= 50264) {
            _ = try reader.takeString(); // table_name
        }

        const checksum = try reader.takeInt(u128, .little);

        // Peek without consuming the header.
        const header = try reader.inner.peek(9);
        const compressed_size = mem.readInt(u32, header[1..5], .little);

        if (compressed_size < 9) return error.InvalidCompressedSize;

        // Includes the method, both sizes, and compressed body.
        const message = try reader.take(compressed_size);
        const control_checksum = zity.cityHash128(message);

        if (checksum != control_checksum) return error.InvalidChecksum;

        // Parse these from message if needed.
        // const method = message[0];
        // const uncompressed_size = mem.readInt(u32, message[5..9], .little);
        // const compressed_body = message[9..];
        
        // while (true) {
        //     const field_id = try reader.takeVarInt();
        //     switch (field_id) {
        //         0 => break, // terminator
        //         1 => _ = try reader.takeByte(), // is_overflows
        //         2 => _ = try reader.takeInt(i32, .little), // bucket_num
        //         3 => if (revision >= 54480) {
        //             const count = try reader.takeVarInt();
        //             for (0..count) |_| {
        //                 _ = try reader.takeInt(i32, .little);
        //             }
        //         } else return Error.InvalidFieldId,
        //         else => return Error.InvalidFieldId,
        //     }
        // }
        //
        // const num_columns = try reader.takeVarInt();
        // const num_rows = try reader.takeVarInt(); 
        //
        // for (0..num_columns) |_| {
        //     _ = try reader.takeString(); // name
        //     _ = try reader.takeString(); // type
        //
        //     if (revision >= 54454) {
        //         const has_custom_serialization = try reader.takeByte();
        //         if (has_custom_serialization == 1) @panic("unimplemented");
        //     }
        //
        //     for (0..num_rows) |_| {
        //     }
        // }
    }
};

pub const Progress = struct {
    pub const Error = Reader.Error;
    pub fn take(reader: *Reader) Error!void {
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
    pub fn take(reader: *Reader) Error!void {
        _ = try reader.takeString();
        _ = try reader.takeString();
    }
};

pub const Log = struct {
    pub const Error = Reader.Error;
    pub fn take(reader: *Reader) Error!void {
        // table_name - always empty
        const table_name = try reader.takeString();
        assert(std.mem.eql(u8, "", table_name));

        const num_columns = try reader.takeVarInt();
        assert(num_columns == 8);

        const num_rows = try reader.takeVarInt();

        var i: u32 = 0;
        while (i < num_rows) : (i += 1) {
            // event_time
            _ = try reader.takeInt(u32, .little);
            // event_time_microseconds
            _ = try reader.takeInt(u32, .little);
            // host_name
            _ = try reader.takeString();
            // query_id
            _ = try reader.takeString();
            // thread_id
            _ = try reader.takeInt(u64, .little);
            // priority
            _ = try reader.takeInt(i8, .little);
            // source
            _ = try reader.takeString();
            // text
            _ = try reader.takeString();
        }
    }
};

pub const ProfileInfo = struct {
    pub const Error = Reader.Error;

    pub fn take(reader: *Reader, revision: u64) Error!void {
        _ = try reader.takeVarInt();    // rows
        _ = try reader.takeVarInt();    // blocks
        _ = try reader.takeVarInt();    // bytes
        _ = try reader.takeByte();      // applied_limit
        _ = try reader.takeVarInt();    // rows_before_limit
        _ = try reader.takeByte();      // obsolete

        if (revision >= 54469) _ = try reader.takeByte(); // applied_aggregation
        if (revision >= 54469) _ = try reader.takeVarInt(); // rows_before_aggregation
    }
};

pub const ProfileEvents = struct {
    pub const Error = Reader.Error || Data.Error;

    pub fn take(reader: *Reader, revision: u64) Error!void {
        try Data.take(reader, revision);
    }
};

pub const Exception = struct {
    pub const Error = Reader.Error || ServerError.Error;

    pub fn read(allocator: Allocator, reader: *Reader) Error!*ServerError {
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

