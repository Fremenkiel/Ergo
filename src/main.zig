const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const File = Io.File;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const posix = std.posix;

const assert = std.debug.assert;

const config = @import("config/root.zig");
const Config = config.Config;

const Ergo = @import("Ergo.zig");
const Stdout = @import("Stdout.zig");

pub fn main(init: std.process.Init) !void {
    const allocator: Allocator = init.arena.allocator();
    const io = init.io;
    var env_map = init.environ_map;

    var stdout = try Stdout.init(io, env_map);
    defer if (stdout) |*s| s.deinit();

    errdefer if (stdout) |*s| s.writeState(.failed) catch {};

    const os_user = if (env_map.get("USER")) |user| user else @panic("Os user not found");

    const conf = try Config.init(allocator);
    defer conf.deinit(allocator);

    conf.* = .{};

    try config.load(allocator, io, conf, init.minimal.args, env_map);

    var app = try Ergo.init(allocator, io, conf, os_user);
    defer app.deinit();

    if (stdout) |*s| try s.writeState(.ready);

    // Blocking
    try app.run();

    if (stdout) |*s| try s.writeState(.exited);

    std.process.exit(0);
}

const testing = std.testing;
const t = @import("t.zig");
const phantom = @import("phantom");
const TestProcess = @import("testing/test_process.zig").TestProcess;

test {
    _ = @import("schema.zig");
    _ = @import("audit/Transaction.zig");
    _ = @import("audit/RowChange.zig");
    _ = @import("postgres/Parser.zig");
}

test "test:main:beforeAll" {
    testing.refAllDecls(@This());

    _ = @import("clickhouse/root.zig");
    // _ = @import("postgres/root.zig");
    // _ = @import("ConnectionManager.zig");
    // _ = @import("Stdout.zig");
    // _ = @import("types.zig");
    // _ = @import("WalStream.zig");
}

// test "main: ensure correct shutdown" {
//     const allocator = testing.allocator;
//     const io = testing.io;
//
    // var template = try phantom.PostgresUnixTemplate.init(allocator, io, "./test/template.db", "/tmp/ergo");
    // defer template.deinit();
    //
    // var instance = try template.spawn(.{
    //     .log_level = .err
    // });
    // defer instance.deinit();
    //
    // const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ instance.endpoint.unix_path });
    // defer allocator.free(socket);
//
//     const db_name = try t.randomDbName(allocator, io);
//     defer allocator.free(db_name);
//
//     // todo: redo this out of docker
//     try t.createTestChDb(allocator, io, db_name);
//     defer t.teardownTestChDb(allocator, io, db_name) catch {};
//
//     var env = try process.Environ.createMap(testing.environ, allocator);
//     defer env.deinit();
//
//     var test_process = try TestProcess.spawn(allocator, io, &env, .{
//         .argv = &[_][]const u8{
//             "./zig-out/bin/ergo",
//             "--config", "./config/config.toml",
//             "--postgres-host", socket,
//             "--clickhouse-database", db_name,
//         },
//         .readiness = .pipe,
//     });
//     defer test_process.deinit();
//
//     try test_process.waitUntilReady(.{ .timeout_ms = 1_000 });
//
//     const term = try test_process.terminate();
//
//     try testing.expect(term == .exited);
//     try testing.expectEqual(0, term.exited);
//
//     // make sure all connections are closed and no slots are hanging.
//     var pg_env = try std.process.Environ.createMap(std.testing.environ, allocator);
//     defer pg_env.deinit();
//     try pg_env.put("PGPASSWORD", "postgres");
//
//     const pg_assert_query = try allocator.print("SELECT * FROM pg_stat_activity WHERE datname = '{s}' AND application_name = '{s}';", .{db_name, Ergo.application_name});
//     defer allocator.free(pg_assert_query);
//
//     var pg_assert_argv = [_][]const u8{ 
//         "psql",
//         "-h", database.socket_path,
//         "-U", "postgres",
//         "-d", "db",
//         "-q", "-t", "-A", // Formatting
//         "-c", pg_assert_query,
//     };
//     const pg_assert_result = try std.process.run(allocator, io, .{ 
//         .argv = &pg_assert_argv,
//         .environ_map = &pg_env, 
//     });
//     defer {
//         allocator.free(pg_assert_result.stdout);
//         allocator.free(pg_assert_result.stderr);
//     }
//
//     if (pg_assert_result.term != .exited or pg_assert_result.term.exited != 0 or pg_assert_result.stderr.len > 0) {
//         std.debug.print("Error: unable to select pg data: {s}\n", .{pg_assert_result.stderr});
//         return error.PgSelectError;
//     }
//
//     try testing.expectEqualStrings("", pg_assert_result.stdout);
// }
//
// test "main ensure full transaction sync on interupt" {
//     const allocator = testing.allocator;
//     const io = testing.io;
//
    // var template = try phantom.PostgresUnixTemplate.init(allocator, io, "./test/template.db", "/tmp/ergo");
    // defer template.deinit();
    //
    // var instance = try template.spawn(.{
    //     .log_level = .err
    // });
    // defer instance.deinit();
    //
    // const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ instance.endpoint.unix_path });
    // defer allocator.free(socket);
//
//     const db_name = try t.randomDbName(allocator, io);
//     defer allocator.free(db_name);
//
//     // todo: redo this out of docker
//     try t.createTestChDb(allocator, io, db_name);
//     defer t.teardownTestChDb(allocator, io, db_name) catch {};
//
//     var env = try process.Environ.createMap(testing.environ, allocator);
//     defer env.deinit();
//
//     var test_process = try TestProcess.spawn(allocator, io, &env, .{
//         .argv = &[_][]const u8{
//             "./zig-out/bin/ergo",
//             "--config", "./config/config.toml",
//             "--postgres-host", socket,
//             "--clickhouse-database", db_name,
//             "--test-pause-at=transaction_received_before_enqueue"
//         },
//         .readiness = .pipe,
//     });
//     defer test_process.deinit();
//
//     try test_process.waitUntilReady(.{ .timeout_ms = 1_000 });
//
//     var pg_env = try std.process.Environ.createMap(std.testing.environ, allocator);
//     defer pg_env.deinit();
//     try pg_env.put("PGPASSWORD", "12345678");
//
//     var pg_argv = [_][]const u8{
//         "psql",
//         "-h", database.socket_path,
//         "-U", "db_rw",
//         "-d", "db",
//         "-a",
//         "-f", "./test_fixtures/shutdown-query.sql"
//     };
//     const pg_result = try std.process.run(allocator, io, .{ 
//         .argv = &pg_argv,
//         .environ_map = &pg_env, 
//     });
//     defer {
//         allocator.free(pg_result.stdout);
//         allocator.free(pg_result.stderr);
//     }
//
//     if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
//         std.debug.print("Error: PSQL failed: {s}\n", .{pg_result.stderr});
//         return error.PsqlExecutionFailed;
//     }
//
//     var buffer: [1024]u8 = undefined;
//     var reader = test_process.child.stdout.?.reader(io, &buffer);
//     const r = &reader.interface;
//
//     while (true) {
//         if (try r.takeDelimiter('\n')) |line| {
//             if (std.mem.indexOf(u8, line, @import("test_hooks.zig").transaction_received_marker) != null) {
//                 break;
//             }
//         } else {
//             if (test_process.state == .failed) {
//                 return error.ChildProcessError;
//             }
//             return error.ChildExitedPrematurelyError;
//         }
//     }
//
//     const term = try test_process.terminate();
//
//     try testing.expect(term == .exited);
//     try testing.expectEqual(0, term.exited);
//
//     var ch_assert_argv = [_][]const u8{ 
//         "clickhouse-client", 
//         "--host", "127.0.0.1",
//         "--port", "9000",
//         "--user", "default",
//         "--password", "clickhouse",
//         "--database", db_name,
//         "--query", "SELECT action, table_name, primary_keys, changed_columns, old_values, new_values, user_id, ip_address FROM entries ORDER BY primary_keys, action DESC" 
//     };
//     const ch_assert_result = try std.process.run(allocator, io, .{ 
//         .argv = &ch_assert_argv,
//     });
//     defer {
//         allocator.free(ch_assert_result.stdout);
//         allocator.free(ch_assert_result.stderr);
//     }
//
//     if (ch_assert_result.term != .exited or ch_assert_result.term.exited != 0 or ch_assert_result.stderr.len > 0) {
//         std.debug.print("Error: unable to select ch data: {s}\n", .{ch_assert_result.stderr});
//         return error.ChSelectError;
//     }
//
//     try testing.expectEqualStrings(
//         "DELETE\tpublic.addresses\t{'id':'1'}\t['id','address_line_1','postal_code','city','country']\t{'address_line_1':'Googleplex','city':'Mountain View','id':'1','country':'US','postal_code':'94043'}\t{}\t42\t192.168.1.50\n" ++
//         "UPDATE\tpublic.addresses\t{'id':'1'}\t['address_line_1','postal_code','city']\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','postal_code':'95014'}\t{'address_line_1':'Googleplex','city':'Mountain View','postal_code':'94043'}\t42\t192.168.1.50\n" ++
//         "INSERT\tpublic.addresses\t{'id':'1'}\t['id','address_line_1','postal_code','city','country']\t{}\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','id':'1','country':'US','postal_code':'95014'}\t42\t192.168.1.50\n" ++
//         "DELETE\tpublic.addresses\t{'id':'2'}\t['id','address_line_1','postal_code','city','country']\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','id':'2','country':'US','postal_code':'95014'}\t{}\t42\t192.168.1.50\n" ++
//         "UPDATE\tpublic.addresses\t{'id':'2'}\t['address_line_1','postal_code','city']\t{'address_line_1':'Googleplex','city':'Mountain View','postal_code':'94043'}\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','postal_code':'95014'}\t42\t192.168.1.50\n" ++
//         "INSERT\tpublic.addresses\t{'id':'2'}\t['id','address_line_1','postal_code','city','country']\t{}\t{'address_line_1':'Googleplex','city':'Mountain View','id':'2','country':'US','postal_code':'94043'}\t42\t192.168.1.50\n",
//         ch_assert_result.stdout,
//     );
//
//     const pg_assert_query = "SELECT active FROM pg_replication_slots WHERE slot_name = 'wal_slot' AND plugin = 'ergo_pgoutput' ORDER BY active LIMIT 1;";
//
//     var pg_assert_argv = [_][]const u8{ 
//         "psql",
//         "-h", database.socket_path,
//         "-U", "db_rw",
//         "-d", "db",
//         "-q", "-t", "-A", // Formatting
//         "-c", pg_assert_query,
//     };
//     const pg_assert_result = try std.process.run(allocator, io, .{ 
//         .argv = &pg_assert_argv,
//         .environ_map = &pg_env, 
//     });
//     defer {
//         allocator.free(pg_assert_result.stdout);
//         allocator.free(pg_assert_result.stderr);
//     }
//
//     if (pg_assert_result.term != .exited or pg_assert_result.term.exited != 0 or pg_assert_result.stderr.len > 0) {
//         std.debug.print("Error: unable to select pg data: {s}\n", .{pg_assert_result.stderr});
//         return error.PgSelectError;
//     }
//
//     try testing.expectEqualStrings("f\n", pg_assert_result.stdout);
// }
//
// test "main: ensure full commits are logged without interupt" {
//     const allocator = testing.allocator;
//     const io = testing.io;
//
    // var template = try phantom.PostgresUnixTemplate.init(allocator, io, "./test/template.db", "/tmp/ergo");
    // defer template.deinit();
    //
    // var instance = try template.spawn(.{
    //     .log_level = .err
    // });
    // defer instance.deinit();
    //
    // const socket = try allocator.print("{s}/.s.PGSQL.5432", .{ instance.endpoint.unix_path });
    // defer allocator.free(socket);
//
//     const db_name = try t.randomDbName(allocator, io);
//     defer allocator.free(db_name);
//
//     // todo: redo this out of docker
//     try t.createTestChDb(allocator, io, db_name);
//     defer t.teardownTestChDb(allocator, io, db_name) catch {};
//
//     var env = try process.Environ.createMap(testing.environ, allocator);
//     defer env.deinit();
//
//     var test_process = try TestProcess.spawn(allocator, io, &env, .{
//         .argv = &[_][]const u8{
//             "./zig-out/bin/ergo",
//             "--config", "./config/config.toml",
//             "--postgres-host", socket,
//             "--clickhouse-database", db_name,
//             "--test-pause-at=transaction_received_before_enqueue"
//         },
//         .readiness = .pipe,
//     });
//     defer test_process.deinit();
//
//     try test_process.waitUntilReady(.{ .timeout_ms = 1_000 });
//
//     var pg_env = try std.process.Environ.createMap(std.testing.environ, allocator);
//     defer pg_env.deinit();
//     try pg_env.put("PGPASSWORD", "12345678");
//
//     var pg_argv = [_][]const u8{
//         "psql",
//         "-h", database.socket_path,
//         "-U", "db_rw",
//         "-d", "db",
//         "-a",
//         "-f", "./test_fixtures/shutdown-query.sql"
//     };
//     const pg_result = try std.process.run(allocator, io, .{ 
//         .argv = &pg_argv,
//         .environ_map = &pg_env, 
//     });
//     defer {
//         allocator.free(pg_result.stdout);
//         allocator.free(pg_result.stderr);
//     }
//
//     if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
//         std.debug.print("Error: PSQL failed: {s}\n", .{pg_result.stderr});
//         return error.PsqlExecutionFailed;
//     }
//
//     var buffer: [1024]u8 = undefined;
//     var reader = test_process.child.stdout.?.reader(io, &buffer);
//     const r = &reader.interface;
//
//     while (true) {
//         if (try r.takeDelimiter('\n')) |line| {
//             if (std.mem.indexOf(u8, line, @import("test_hooks.zig").transaction_received_marker) != null) {
//                 break;
//             }
//         } else {
//             if (test_process.state == .failed) {
//                 return error.ChildProcessError;
//             }
//             return error.ChildExitedPrematurelyError;
//         }
//     }
//
//     const term = try test_process.terminate();
//
//     try testing.expect(term == .exited);
//     try testing.expectEqual(0, term.exited);
//
//     var ch_assert_argv = [_][]const u8{ 
//         "clickhouse-client", 
//         "--host", "127.0.0.1",
//         "--port", "9000",
//         "--user", "default",
//         "--password", "clickhouse",
//         "--database", db_name,
//         "--query", "SELECT action, table_name, primary_keys, changed_columns, old_values, new_values, user_id, ip_address FROM entries ORDER BY primary_keys, action DESC" 
//     };
//     const ch_assert_result = try std.process.run(allocator, io, .{ 
//         .argv = &ch_assert_argv,
//     });
//     defer {
//         allocator.free(ch_assert_result.stdout);
//         allocator.free(ch_assert_result.stderr);
//     }
//
//     if (ch_assert_result.term != .exited or ch_assert_result.term.exited != 0 or ch_assert_result.stderr.len > 0) {
//         std.debug.print("Error: unable to select ch data: {s}\n", .{ch_assert_result.stderr});
//         return error.ChSelectError;
//     }
//
//     try testing.expectEqualStrings(
//         "DELETE\tpublic.addresses\t{'id':'1'}\t['id','address_line_1','postal_code','city','country']\t{'address_line_1':'Googleplex','city':'Mountain View','id':'1','country':'US','postal_code':'94043'}\t{}\t42\t192.168.1.50\n" ++
//         "UPDATE\tpublic.addresses\t{'id':'1'}\t['address_line_1','postal_code','city']\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','postal_code':'95014'}\t{'address_line_1':'Googleplex','city':'Mountain View','postal_code':'94043'}\t42\t192.168.1.50\n" ++
//         "INSERT\tpublic.addresses\t{'id':'1'}\t['id','address_line_1','postal_code','city','country']\t{}\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','id':'1','country':'US','postal_code':'95014'}\t42\t192.168.1.50\n" ++
//         "DELETE\tpublic.addresses\t{'id':'2'}\t['id','address_line_1','postal_code','city','country']\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','id':'2','country':'US','postal_code':'95014'}\t{}\t42\t192.168.1.50\n" ++
//         "UPDATE\tpublic.addresses\t{'id':'2'}\t['address_line_1','postal_code','city']\t{'address_line_1':'Googleplex','city':'Mountain View','postal_code':'94043'}\t{'address_line_1':'1 Apple Park Way','city':'Cupertino','postal_code':'95014'}\t42\t192.168.1.50\n" ++
//         "INSERT\tpublic.addresses\t{'id':'2'}\t['id','address_line_1','postal_code','city','country']\t{}\t{'address_line_1':'Googleplex','city':'Mountain View','id':'2','country':'US','postal_code':'94043'}\t42\t192.168.1.50\n",
//         ch_assert_result.stdout,
//     );
// }
//
// test "correct shutdown" {
// }
//
// test "do data loss on shutdown and boot" {
// }
//
// test "receive commandComplete and recover" {
// }
//
// test "receive readyForQuery and recover" {
// }
//
