const std = @import("std");

const Io = std.Io;
const mem = std.mem;

const pg = @import("pg/root.zig");
const ssl = @import("ssl");

pub const ConnectionStates = enum {
    streaming,
    probing,
};

pub const ConnectionManager = struct {
    pub const PgConfig = struct {
        host: []const u8,
        port: ?u16,
        sslmode: TLS = .off,
        username: []const u8,
        password: ?[]const u8,
        database: []const u8,
        timeout_ms: i32 = 500,
        application_name: []const u8,

        pub const TLS = ssl.TLS;
    };

    allocator: mem.Allocator,
    io: Io,

    pg_config: PgConfig,

    mutex: Io.Mutex,
    cond_streaming: Io.Condition,
    cond_probing: Io.Condition,
    state: ConnectionStates,

    pub fn init(allocator: mem.Allocator, io: Io, conf: PgConfig) @This() {
        return .{
            .allocator = allocator,
            .io = io,
            .pg_config = conf,
            .mutex = .init,
            .cond_streaming = .init,
            .cond_probing = .init,
            .state = .probing,
        };
    }

    fn sleep(self: *@This(), backoff_ms: u64, max_backoff_ms: u64) !u64 {
        try Io.sleep(self.io, Io.Duration{ .nanoseconds = backoff_ms * std.time.ns_per_ms }, .real);
        if (backoff_ms < max_backoff_ms) {
            return backoff_ms * 2;
        }
        return backoff_ms;
    }

    pub fn runProber(self: *@This()) anyerror!void {
        var backoff_ms: u64 = 100;
        const max_backoff_ms: u64 = 10_000;

        while (true) {
            {
                try self.mutex.lock(self.io);
                defer self.mutex.unlock(self.io);

                while (self.state == .streaming) {
                    try self.cond_probing.wait(self.io, &self.mutex);
                }
            }

            {
                var conn = pg.Conn.init(self.io, self.allocator, .{
                    .host = self.pg_config.host,
                    .port = self.pg_config.port,
                    .tls = self.pg_config.sslmode,
                    .timeout_ms = self.pg_config.timeout_ms,
                    .username = self.pg_config.username,
                    .password = self.pg_config.password,
                    .database = self.pg_config.database,
                    .application_name = self.pg_config.application_name,
                    .startup_parameters = null
                }) catch {
                    backoff_ms = try self.sleep(backoff_ms, max_backoff_ms);
                    continue;
                };
                defer conn.deinit();

                conn.auth() catch {
                    backoff_ms = try self.sleep(backoff_ms, max_backoff_ms);
                    continue;
                };
            }

            try self.mutex.lock(self.io);
            self.state = .streaming;

            self.cond_streaming.signal(self.io);
            self.mutex.unlock(self.io);

            backoff_ms = 100;
        }
    }

    pub fn reportDisconnectAndWait(self: *@This()) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        self.state = .probing;
        self.cond_probing.signal(self.io);

        while (self.state != .streaming) {
            try self.cond_streaming.wait(self.io, &self.mutex);
        }
    }
};
