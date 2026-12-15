const std = @import("std");

const Io = std.Io;
const File = Io.File;

pub const transaction_received_marker =
"TEST_HOOK transaction_received_before_enqueue";

pub const TransactionReceivedBarrier = struct {
    armed: bool = true,

    pub const Error = File.Writer.Error || Io.Cancelable;

    pub fn reach(
    self: *@This(),
    io: Io,
    shutdown_event: *Io.Event,
) Error!void {
        if (!self.armed) return;
        self.armed = false;

        try File.stdout().writeStreamingAll(
        io,
        transaction_received_marker ++ "\n",
        );

        try shutdown_event.wait(io);
    }
};
