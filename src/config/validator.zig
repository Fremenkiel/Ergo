const std = @import("std");

const root = @import("root.zig");
const Config = root.Config;

pub const ValidateError = error{
// postgres
InvalidPostgresHost,
InvalidPostgresPort,
InvalidPostgresDatabase,
InvalidPostgresUser,
InvalidPostgresSlot,
InvalidPostgresPublication,

// clickhouse config
InvalidClickhouseHost,
InvalidClickhousePort,
InvalidClickhouseDatabase,
InvalidClickhouseUser,

// replication config
InvalidReplicationBatchSize,
InvalidReplicationFlushIntervalMs,
};

pub fn validate(config: *Config) ValidateError!void {
    if (config.postgres.host.len == 0) return ValidateError.InvalidPostgresHost;
    if (!isUnix(config.postgres.host) and config.postgres.port == null) return ValidateError.InvalidPostgresPort;
    if (config.postgres.database.len == 0) return ValidateError.InvalidPostgresDatabase;
    if (config.postgres.user.len == 0) return ValidateError.InvalidPostgresUser;
    if (config.postgres.slot.len == 0) return ValidateError.InvalidPostgresSlot;
    if (config.postgres.publication.len == 0) return ValidateError.InvalidPostgresPublication;

    if (config.clickhouse.host.len == 0) return ValidateError.InvalidClickhouseHost;
    if (config.clickhouse.port == null) return ValidateError.InvalidClickhousePort;
    if (config.clickhouse.database.len == 0) return ValidateError.InvalidClickhouseDatabase;
    if (config.clickhouse.user.len == 0) return ValidateError.InvalidClickhouseUser;

    if (config.replication.batch_size == null) return ValidateError.InvalidReplicationBatchSize;
    if (config.replication.flush_interval_ms == null) return ValidateError.InvalidReplicationFlushIntervalMs;
}

fn isUnix(host: []const u8) bool {
    if (host.len < 1) return false;
    if (host[0] == '/') return true;
    if (std.mem.startsWith(u8, host, "./")) return true;
    if (std.mem.startsWith(u8, host, "unix://")) return true;

    return false;
}

const testing = std.testing;

test "validator: ensure correct validation" {
    var config: Config = .{};

    try testing.expectEqual(ValidateError.InvalidPostgresHost, validate(&config));

    config.postgres.host = "localhost";

    try testing.expectEqual(ValidateError.InvalidPostgresPort, validate(&config));

    config.postgres.port = 5432;

    try testing.expectEqual(ValidateError.InvalidPostgresDatabase, validate(&config));

    config.postgres.database = "db";

    try testing.expectEqual(ValidateError.InvalidPostgresUser, validate(&config));

    config.postgres.user = "postgres";

    try testing.expectEqual(ValidateError.InvalidPostgresSlot, validate(&config));

    config.postgres.slot = "wal_slot";

    try testing.expectEqual(ValidateError.InvalidPostgresPublication, validate(&config));

    config.postgres.publication = "db_pub";

    try testing.expectEqual(ValidateError.InvalidClickhouseHost, validate(&config));

    config.clickhouse.host = "localhost";

    try testing.expectEqual(ValidateError.InvalidClickhousePort, validate(&config));

    config.clickhouse.port = 5432;

    try testing.expectEqual(ValidateError.InvalidClickhouseDatabase, validate(&config));

    config.clickhouse.database = "db";

    try testing.expectEqual(ValidateError.InvalidClickhouseUser, validate(&config));

    config.clickhouse.user = "postgres";

    try testing.expectEqual(ValidateError.InvalidReplicationBatchSize, validate(&config));

    config.replication.batch_size = 500;

    try testing.expectEqual(ValidateError.InvalidReplicationFlushIntervalMs, validate(&config));

    config.replication.flush_interval_ms = 1_000;

    try validate(&config);
}

test "validator: ensure no port check for unix" {
    var config: Config = .{};

    try testing.expectEqual(ValidateError.InvalidPostgresHost, validate(&config));

    config.postgres.host = "/tmp/sock";

    try testing.expectEqual(ValidateError.InvalidPostgresDatabase, validate(&config));
}
