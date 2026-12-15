const std = @import("std");

const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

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
