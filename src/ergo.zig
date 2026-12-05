const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;

const Config = @import("config/root.zig").Config;

const ChClient = @import("ch_client.zig").ChClient;
const PgClient = @import("pg_client.zig").PgClient;
const PgConfig = @import("pg").PgConfig;

const ConnectionManager = @import("connection_manager.zig").ConnectionManager;
const WalStream = @import("wal_stream.zig").WalStream;

const test_hooks = @import("test_hooks.zig");

pub const application_name = "Ergo";

pub const Ergo = struct {
    allocator: Allocator,
    io: Io,

    clickhouse_client: ChClient,

    streamer: WalStream,

    connection_manager: ConnectionManager,
    transaction_received_barrier: test_hooks.TransactionReceivedBarrier = .{},
    prober_future: ?Io.Future(anyerror!void) = null,

    sigcall_future: ?Io.Future(void) = null,

    shutdown_event: Io.Event = .unset,

    pub fn init(allocator: Allocator, io: Io, config: *Config, os_user: []const u8) !*@This() {
        // Initialize in place: the clients contain self-references, and the
        // streamer and background tasks retain pointers into this allocation.
        const ergo = try allocator.create(Ergo);
        errdefer allocator.destroy(ergo);

        ergo.* = .{
            .allocator = allocator,
            .io = io,
            .clickhouse_client = undefined,
            .connection_manager = undefined,
            .streamer = undefined,
        };

        ergo.clickhouse_client = ChClient.init(allocator, io, .{
            .host = config.clickhouse.host,
            .port = config.clickhouse.port.?,
            .database = config.clickhouse.database,
            .username = config.clickhouse.user,
            .password = config.clickhouse.password,
            .application_name = application_name,
        }, os_user);

        errdefer ergo.clickhouse_client.deinit();
        try ergo.clickhouse_client.connect();

        // implement these
        _ = config.replication.batch_size;

        // todo: redo this (Kevin)
        // const pg_config: PgConfig = ;

        var postgres_client = try PgClient.init(allocator, io, .{
            .host = config.postgres.host,
            .port = config.postgres.port,
            .database = config.postgres.database,
            .username = config.postgres.user,
            .password = config.postgres.password,
            .application_name = application_name,
            .timeout_ms = 10_000,
            .tls = config.postgres.sslmode
        });
        errdefer postgres_client.deinit();

        ergo.connection_manager = ConnectionManager.init(allocator, io, .{
            .host = config.postgres.host,
            .port = config.postgres.port,
            .database = config.postgres.database,
            .username = config.postgres.user,
            .password = config.postgres.password,
            .application_name = application_name,
            .timeout_ms = 10_000,
            .tls = config.postgres.sslmode
        });

        const barrier_ptr = if (config.test_pause_at) |test_pause_at| switch (test_pause_at) {
            .transaction_received_before_enqueue => &ergo.transaction_received_barrier,
        } else null;

        ergo.streamer = WalStream.init(
            allocator,
            io,
            &ergo.clickhouse_client,
            postgres_client,
            &ergo.connection_manager,
            config.replication.flush_interval_ms.?,
            barrier_ptr,
        );
        errdefer ergo.streamer.deinit();

        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .INT);
        posix.sigaddset(&mask, .TERM);

        posix.sigprocmask(posix.SIG.BLOCK, &mask, null);

        ergo.prober_future = try io.concurrent(ConnectionManager.runProber, .{&ergo.connection_manager});
        errdefer if (ergo.prober_future) |*future| {
            future.cancel(io) catch {};
        };

        ergo.sigcall_future = try io.concurrent(waitForSignal, .{ ergo, mask });
        errdefer if (ergo.sigcall_future) |*future| future.cancel(io);

        try ergo.streamer.startStreaming(config.postgres.slot);

        return ergo;
    }
    
    pub fn deinit(self: *@This()) void {
        self.streamer.endStreaming() catch |err| std.log.err("Error: An error occurred while ending stream: {s}\n", .{ @errorName(err) });

        if (self.prober_future) |*future| {
            future.cancel(self.io) catch {};
            self.prober_future = null;
        }

        if (self.sigcall_future) |*fut| {
            fut.cancel(self.io);
            self.sigcall_future = null;
        }

        self.streamer.deinit();
        self.clickhouse_client.disconnect();
        self.clickhouse_client.deinit();

        self.allocator.destroy(self);
    }

    pub fn waitForSignal(self: *@This(), mask: posix.sigset_t) void {
        var signals = mask;
        var signal: c_int = undefined;

        if (std.c.sigwait(&signals, &signal) == 0) {
            self.shutdown_event.set(self.io);
        }
    }

    pub fn run(self: *@This()) !void {
        try self.streamer.stream(&self.shutdown_event);
    }

};
