const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;

const Config = @import("config/root.zig").Config;

const clickhouse = @import("clickhouse/root.zig");
const postgres = @import("postgres/root.zig");

const ConnectionManager = @import("ConnectionManager.zig");
const WalStream = @import("wal_stream.zig").WalStream;

const test_hooks = @import("test_hooks.zig");

pub const application_name = "Ergo";

pub const Ergo = struct {
    allocator: Allocator,
    io: Io,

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
            .connection_manager = undefined,
            .streamer = undefined,
        };

        var clickhouse_client = try clickhouse.Client.init(
        allocator,
        io,
        config.clickhouse.host,
        config.clickhouse.port.?,
        config.clickhouse.sslmode,
        config.clickhouse.user,
        config.clickhouse.password,
        config.clickhouse.database,
        application_name,
        os_user,
        .{});
        errdefer clickhouse_client.deinit();

        // todo: implement these (KSWA)
        _ = config.replication.batch_size;

        var postgres_client = try postgres.Client.init(
        allocator,
        io,
        config.postgres.host,
        config.postgres.port,
        config.postgres.sslmode,
        config.postgres.user,
        config.postgres.password,
        config.postgres.database,
        application_name,
        config.postgres.slot,
        config.postgres.publication,
        .{});
        errdefer postgres_client.deinit();

        ergo.connection_manager = ConnectionManager.init(allocator, io, config.postgres);

        const barrier_ptr = if (config.test_pause_at) |test_pause_at| switch (test_pause_at) {
            .transaction_received_before_enqueue => &ergo.transaction_received_barrier,
        } else null;

        ergo.streamer = WalStream.init(
            allocator,
            io,
            clickhouse_client,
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

        try ergo.streamer.startStreaming();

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
