//! PostgreSQL's text forms that the PostgreSQL dialect and the wire
//! server share, with no dependency but std.

/// Arrays: array_in()'s syntax read, array_out()'s written.
pub const array = @import("array.zig");
/// bytea: byteain(), byteaout().
pub const bytea = @import("bytea.zig");
/// Network addresses: inet, cidr, macaddr and macaddr8.
pub const net = @import("net.zig");

test {
    _ = array;
    _ = bytea;
    _ = net;
}
