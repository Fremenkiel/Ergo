const std = @import("std");
const mem = std.mem;

const Io = std.Io;

const config = @import("config/root.zig");
const postgres = @import("postgres/root.zig");
const ssl = @import("ssl");

const Ergo = @import("Ergo.zig");

pub const ConnectionStates = enum {
    streaming,
    probing,
};

pub const ConnectionManager = @This();

allocator: mem.Allocator,
io: Io,

postgres_config: config.Config.PostgresConfig,

mutex: Io.Mutex,
cond_streaming: Io.Condition,
cond_probing: Io.Condition,
state: ConnectionStates,

pub const Error = Io.Cancelable;

pub fn init(allocator: mem.Allocator, io: Io, postgres_config: config.Config.PostgresConfig) ConnectionManager {
    return .{
        .allocator = allocator,
        .io = io,
        .postgres_config = postgres_config,
        .mutex = .init,
        .cond_streaming = .init,
        .cond_probing = .init,
        .state = .probing,
    };
}

fn sleep(c: *ConnectionManager, backoff_ms: u64, max_backoff_ms: u64) Error!u64 {
    try Io.sleep(c.io, Io.Duration{ .nanoseconds = backoff_ms * std.time.ns_per_ms }, .real);
    if (backoff_ms < max_backoff_ms) {
        return backoff_ms * 2;
    }
    return backoff_ms;
}

pub fn runProber(c: *ConnectionManager) Error!void {
    var backoff_ms: u64 = 100;
    const max_backoff_ms: u64 = 10_000;

    while (true) {
        {
            try c.mutex.lock(c.io);
            defer c.mutex.unlock(c.io);

            while (c.state == .streaming) {
                try c.cond_probing.wait(c.io, &c.mutex);
            }
        }

        {
            var postgres_client = postgres.Client.init(
            c.allocator,
            c.io,
            c.postgres_config.host,
            c.postgres_config.port,
            c.postgres_config.sslmode,
            c.postgres_config.user,
            c.postgres_config.password,
            c.postgres_config.database,
            Ergo.application_name,
            c.postgres_config.slot,
            c.postgres_config.publication,
            .{}) catch {
                backoff_ms = try c.sleep(backoff_ms, max_backoff_ms);
                continue;
            };

            defer postgres_client.deinit();
        }

        try c.mutex.lock(c.io);
        c.state = .streaming;

        c.cond_streaming.signal(c.io);
        c.mutex.unlock(c.io);

        backoff_ms = 100;
    }
}

pub fn reportDisconnectAndWait(c: *ConnectionManager) Error!void {
    try c.mutex.lock(c.io);
    defer c.mutex.unlock(c.io);

    c.state = .probing;
    c.cond_probing.signal(c.io);

    while (c.state != .streaming) {
        try c.cond_streaming.wait(c.io, &c.mutex);
    }
}
