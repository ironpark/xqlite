//! PostgreSQL's macaddr and macaddr8, stored as their text as
//! macaddr_out() writes it ('08:00:2b:01:02:03', pkg/pgtext/src/net.zig):
//! pairs of lower case digits, whose order is the bytes', so that they
//! compare, sort and are indexed as text. What a literal or a parameter
//! met by one is read by, netops.zig puts around it.
//!
//! Engine functions: xq_pg_macaddr(x), xq_pg_macaddr8(x), the casts
//! (macaddr8's reads a macaddr too, ff:fe in the middle) and what is
//! stored into a column; xq_pg_macaddr8_to_macaddr(m); the operators ~,
//! &, | and trunc() of each type. Function: macaddr8_set7bit(m).

const std = @import("std");
const dfunc = @import("../func.zig");
const api = @import("../../vdbe/api.zig");
const int = @import("../../sql/sqlite_int.zig");
const net = @import("pgtext").net;

const Context = dfunc.Context;
const Mem = dfunc.Mem;
const det: dfunc.Options = .{ .deterministic = true };

const Mac = [6]u8;
const Mac8 = [8]u8;

pub const macaddr_in = dfunc.typed("xq_pg_macaddr", det, Conv, same(Mac));
pub const macaddr8_in = dfunc.typed("xq_pg_macaddr8", det, Conv, same(Mac8));
pub const to_macaddr = dfunc.typed("xq_pg_macaddr8_to_macaddr", det, Conv, toMac);

pub const engine_functions = [_]int.FuncDef{
    macaddr_in,
    macaddr8_in,
    to_macaddr,
    dfunc.typed("xq_pg_macaddr_not", det, Conv, not(Mac)),
    dfunc.typed("xq_pg_macaddr_and", det, Conv, bitwise(Mac, .@"and")),
    dfunc.typed("xq_pg_macaddr_or", det, Conv, bitwise(Mac, .@"or")),
    dfunc.typed("xq_pg_macaddr_trunc", det, Conv, trunc(Mac)),
    dfunc.typed("xq_pg_macaddr8_not", det, Conv, not(Mac8)),
    dfunc.typed("xq_pg_macaddr8_and", det, Conv, bitwise(Mac8, .@"and")),
    dfunc.typed("xq_pg_macaddr8_or", det, Conv, bitwise(Mac8, .@"or")),
    dfunc.typed("xq_pg_macaddr8_trunc", det, Conv, trunc(Mac8)),
};

pub const functions = [_]int.FuncDef{
    dfunc.typed("macaddr8_set7bit", det, Conv, struct {
        fn f(ctx: *Context, m_arg: Mac8) void {
            var m = m_arg;
            m[0] |= 0x02;
            result(ctx, &m);
        }
    }.f),
};

/// The arguments (dfunc.typed()): NULL makes the result NULL.
const Conv = struct {
    pub fn arg(comptime T: type, ctx: *Context, m: *Mem) ?T {
        if (dfunc.isNull(m)) {
            api.resultNull(ctx);
            return null;
        }
        const s = dfunc.text(ctx, m) orelse return null;
        const n = @typeInfo(T).array.len;
        return net.parseMac(s, n) catch |err| {
            switch (err) {
                error.Syntax => @import("inet.zig").syntaxError(ctx, if (n == 6) "macaddr" else "macaddr8", s),
                error.Octet => {
                    var msg: [160]u8 = undefined;
                    api.resultErrorState(ctx, .of("22003"), std.fmt.bufPrint(&msg, "invalid octet value in \"macaddr\" value: \"{s}\"", .{s[0..@min(s.len, 100)]}) catch unreachable);
                },
            }
            return null;
        };
    }
};

fn result(ctx: *Context, b: []const u8) void {
    var buf: [net.max_len]u8 = undefined;
    api.resultText(ctx, net.formatMac(&buf, b), .transient);
}

fn same(comptime T: type) fn (*Context, T) void {
    return struct {
        fn f(ctx: *Context, m: T) void {
            result(ctx, &m);
        }
    }.f;
}

fn toMac(ctx: *Context, m: Mac8) void {
    if (m[3] != 0xff or m[4] != 0xfe) return api.resultErrorFields(ctx, .of("22003"), .{
        .message = "macaddr8 data out of range to convert to macaddr",
        .hint = "Only addresses that have FF and FE as values in the 4th and 5th bytes from the left, for example xx:xx:xx:ff:fe:xx:xx:xx, are eligible to be converted from macaddr8 to macaddr.",
    });
    result(ctx, &.{ m[0], m[1], m[2], m[5], m[6], m[7] });
}

fn not(comptime T: type) fn (*Context, T) void {
    return struct {
        fn f(ctx: *Context, m_arg: T) void {
            var m = m_arg;
            for (&m) |*b| b.* = ~b.*;
            result(ctx, &m);
        }
    }.f;
}

fn bitwise(comptime T: type, comptime op: enum { @"and", @"or" }) fn (*Context, T, T) void {
    return struct {
        fn f(ctx: *Context, a: T, b: T) void {
            var m = a;
            for (&m, b) |*x, y| x.* = if (op == .@"and") x.* & y else x.* | y;
            result(ctx, &m);
        }
    }.f;
}

/// The manufacturer's three bytes, the others 0.
fn trunc(comptime T: type) fn (*Context, T) void {
    return struct {
        fn f(ctx: *Context, m_arg: T) void {
            var m = m_arg;
            @memset(m[3..], 0);
            result(ctx, &m);
        }
    }.f;
}
