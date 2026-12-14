const std = @import("std");
const mem = std.mem;

const Io = std.Io;
const DefaultPrng = std.Random.DefaultPrng;

pub fn getRandom(io: Io) DefaultPrng {
    var seed: u64 = undefined;
    Io.random(io, mem.asBytes(&seed));
    return DefaultPrng.init(seed);
}
