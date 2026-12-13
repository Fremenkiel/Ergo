const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const ClickHouseType = enum {
    UInt64,
    String,
    DateTime64,
    Array,
    Enum8,
    Map,
    LowCardinality,
    IPv4,
};
